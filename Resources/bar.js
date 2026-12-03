// Codex 桌面版输入框上方的会话统计条。
// 由 CodexSessionBar 通过 CDP 的 Page.addScriptToEvaluateOnNewDocument 在页面脚本之前注入：
// 1. 监听页面 MessagePort 上的 app-server 通知（turn/item/delta），算实时耗时、首字和速度；
// 2. 助手读 rollout 后调用 window.__csb.setRollout 推来精确 token、上下文、缓存命中和花费；
// 3. 把统计条挂到 Codex 自带的 [data-above-composer-portal] 里，并把当前对话 id 通过 __csbHost 告诉助手。
;(() => {
  if (window.__csb) return

  const REFRESH_MS = 500
  // 生成窗口太短时速度不稳定，不显示
  const MIN_WINDOW_MS = 300
  const CONTEXT_WARNING = 70
  const CONTEXT_ERROR = 90
  const NO_DATA = '-'
  const GEN_ITEMS = new Set(['reasoning', 'agentMessage', 'plan'])
  const DELTA = /^item\/(agentMessage|reasoning|plan)\/\w*[Dd]elta$/

  const S = (window.__csb = {
    live: new Map(), // threadId -> 页面观察到的轮次状态
    rollout: new Map(), // threadId -> 助手推来的 rollout 摘要
    currentId: null,
    setRollout(id, summary) {
      const prev = S.rollout.get(id)
      const live = S.live.get(id)
      // 当前轮新增了精确记录，之前的估算已被覆盖，从零重新估算
      if (live?.turn && prev) {
        const a = prev.turns?.[live.turn.id]?.records ?? 0
        const b = summary.turns?.[live.turn.id]?.records ?? 0
        if (b > a) live.turn.estSinceRecord = 0
      }
      S.rollout.set(id, summary)
      schedule()
    },
    // 助手中途连上时要重载页面装监听，重载会回到首页；用 React Router 导航回原对话
    async openThread(id) {
      for (let i = 0; i < 50; i++) {
        const router = findRouter()
        if (router) {
          await router.navigate(`/local/${id}`)
          return true
        }
        await new Promise(r => setTimeout(r, 200))
      }
      return false
    },
  })

  function findRouter() {
    const root = document.getElementById('root')
    const key = root && Object.keys(root).find(k => k.startsWith('__reactContainer$'))
    if (!key) return null
    const stack = [root[key].stateNode?.current ?? root[key]]
    for (let n = 0; stack.length && n < 50_000; n++) {
      const f = stack.pop()
      const r = f.memoizedProps?.value?.router ?? f.memoizedProps?.router
      if (r && typeof r.navigate === 'function') return r
      if (f.sibling) stack.push(f.sibling)
      if (f.child) stack.push(f.child)
    }
    return null
  }

  // ---------- 流式通知 ----------

  const CJK = /[　-鿿가-힯＀-￯]/
  function estimateTokens(text) {
    let cjk = 0
    let other = 0
    for (const ch of text) CJK.test(ch) ? cjk++ : other++
    return cjk + other / 4
  }

  function liveOf(id) {
    let t = S.live.get(id)
    if (!t) S.live.set(id, (t = { turn: null, last: null }))
    return t
  }

  // 同一条通知会从 2～3 个 MessagePort 各到一份，发出时间也不一定相同，只能按内容去重。
  // 同一条目 3 秒内内容完全相同的两段增量会被当成一份，只少算极少量 token
  const recent = new Map()
  function duplicate(n) {
    const key = n.method + JSON.stringify(n.params)
    const now = Date.now()
    if (recent.has(key) && now - recent.get(key) < 3000) return true
    recent.set(key, now)
    if (recent.size > 2000) for (const [k, t] of recent) if (now - t > 3000) recent.delete(k)
    return false
  }

  function onNotification(n) {
    const p = n.params
    if (!p || typeof p.threadId !== 'string') return
    if (duplicate(n)) return
    const th = liveOf(p.threadId)
    const now = Date.now()
    const type = p.item?.type
    const isTool = type && !GEN_ITEMS.has(type) && type !== 'userMessage'
    if (n.method === 'turn/started') {
      th.turn = { id: p.turn?.id, startedAt: now, firstAt: null, openTools: new Set(), lastToolEnd: 0, estSinceRecord: 0 }
    } else if (!th.turn || (p.turnId && p.turnId !== th.turn.id && n.method !== 'turn/completed')) {
      return
    } else if (n.method === 'turn/completed') {
      if (p.turn?.id !== th.turn.id) return
      const turn = th.turn
      th.last = { id: turn.id, durationMs: p.turn?.durationMs ?? now - turn.startedAt, ttftMs: turn.firstAt ? turn.firstAt - turn.startedAt : null }
      th.turn = null
    } else if (n.method === 'item/started' && GEN_ITEMS.has(type)) {
      th.turn.firstAt ??= now
    } else if (n.method === 'item/started' && isTool) {
      th.turn.openTools.add(p.item.id)
    } else if (n.method === 'item/completed' && isTool) {
      th.turn.openTools.delete(p.item.id)
      th.turn.lastToolEnd = now
    } else if (DELTA.test(n.method) && typeof p.delta === 'string') {
      th.turn.firstAt ??= now
      th.turn.estSinceRecord += estimateTokens(p.delta)
    } else {
      return
    }
    if (p.threadId === S.currentId) schedule()
  }

  function tap(e) {
    const d = e.data
    if (!Array.isArray(d) || d[0] !== 'push') return
    const pipe = d[1]
    if (!Array.isArray(pipe) || pipe[0] !== 'pipeline') return
    const args = pipe[3]
    if (!Array.isArray(args)) return
    const n = args[0]
    if (!n || typeof n.method !== 'string') return
    if (n.method.startsWith('turn/') || n.method.startsWith('item/')) {
      try {
        onNotification(n)
      } catch (err) {
        console.warn('[codex-session-bar]', err)
      }
    }
  }

  const addListener = MessagePort.prototype.addEventListener
  MessagePort.prototype.addEventListener = function (type, fn, opts) {
    if (type === 'message') addListener.call(this, 'message', tap)
    return addListener.call(this, type, fn, opts)
  }
  const onmessage = Object.getOwnPropertyDescriptor(MessagePort.prototype, 'onmessage')
  Object.defineProperty(MessagePort.prototype, 'onmessage', {
    configurable: true,
    get: onmessage.get,
    set(fn) {
      addListener.call(this, 'message', tap)
      return onmessage.set.call(this, fn)
    },
  })

  // ---------- 显示 ----------

  function formatDuration(ms) {
    const seconds = Math.floor(ms / 1000)
    if (seconds < 60) return `${seconds}s`
    const minutes = Math.floor(seconds / 60)
    if (minutes < 60) return `${minutes}m ${seconds % 60}s`
    return `${Math.floor(minutes / 60)}h ${minutes % 60}m`
  }

  function formatCount(v) {
    if (v < 1000) return String(v)
    if (v < 10_000) return `${Number((v / 1000).toFixed(1))}k`
    if (v < 1_000_000) return `${Math.round(v / 1000)}k`
    if (v < 10_000_000) return `${Number((v / 1_000_000).toFixed(1))}M`
    return `${Math.round(v / 1_000_000)}M`
  }

  function formatTokensCn(v) {
    const trim = x => x.toFixed(2).replace(/\.?0+$/, '')
    if (v >= 100_000_000) return `${trim(v / 100_000_000)} 亿`
    if (v >= 10_000) return `${trim(v / 10_000)} 万`
    return String(Math.round(v))
  }

  function compute(id, now) {
    const live = S.live.get(id)
    const r = S.rollout.get(id)
    const turn = live?.turn ?? null
    const streaming = turn !== null

    let speed = null
    let ttft = null
    let turnMs = null
    // 速度 = 输出 token / 模型请求耗时（不含工具执行，扣掉首字时间）。
    // 请求耗时取 rollout 的真实区间：代理会成块转发，页面上条目的起止时间比实际生成短得多，不能用
    if (streaming) {
      const rt = r?.turns?.[turn.id]
      ttft = rt?.ttftMs ?? (turn.firstAt ? turn.firstAt - turn.startedAt : null)
      if (ttft != null) {
        // 进行中的请求从最近一次工具结果或 token 记录开始算；工具执行期间不累加
        const stepStart = Math.max(rt?.stepStartMs ?? turn.startedAt, turn.lastToolEnd)
        const running = turn.openTools.size === 0 ? Math.max(0, now - stepStart) : 0
        const ms = (rt?.genMs ?? 0) + running - ttft
        const tokens = (rt?.output ?? 0) + turn.estSinceRecord
        if (ms >= MIN_WINDOW_MS && tokens > 0) speed = tokens / (ms / 1000)
      }
      turnMs = now - turn.startedAt
    } else {
      const lastId = live?.last?.id ?? r?.lastTurnId
      const rt = lastId ? r?.turns?.[lastId] : null
      const lv = live?.last && live.last.id === lastId ? live.last : null
      turnMs = rt?.durationMs ?? lv?.durationMs ?? null
      ttft = rt?.ttftMs ?? lv?.ttftMs ?? null
      const output = rt?.output ?? 0
      const ms = (rt?.genMs ?? 0) - (ttft ?? 0)
      if (output > 0 && ms >= MIN_WINDOW_MS) speed = output / (ms / 1000)
    }
    // 累计 = 主对话和子代理所有轮次区间的并集（并发不重复计），加上进行中的轮次
    const list = (r?.intervals ?? []).map(x => x.slice())
    for (const tid of [id, ...(r?.children ?? [])]) {
      const t = S.live.get(tid)?.turn
      if (t) list.push([t.startedAt, now])
    }
    return { streaming, speed, ttft, turnMs, totalMs: unionMs(list), r }
  }

  function unionMs(list) {
    list.sort((a, b) => a[0] - b[0])
    let total = 0
    let end = -Infinity
    for (const [s, e] of list) {
      if (e <= end) continue
      total += e - Math.max(s, end)
      end = e
    }
    return total
  }

  const bar = document.createElement('div')
  bar.id = 'csb-bar'
  const style = document.createElement('style')
  // 与 mod 同样的结构：标签淡显、数值正常，组间用 · 分隔；颜色、字体用 Codex 自己的主题变量，跟随亮暗色
  style.textContent = `
#csb-bar{display:flex;justify-content:space-between;align-items:center;column-gap:16px;padding:0 12px 6px;font-size:12px;line-height:18px;white-space:nowrap;font-variant-numeric:tabular-nums;user-select:none;cursor:default;color:var(--color-token-text-secondary,inherit)}
#csb-bar .csb-left{min-width:0;flex:0 1 auto;overflow:hidden;text-overflow:ellipsis}
#csb-bar .csb-right{flex:0 0 auto}
#csb-bar .csb-l{color:var(--color-token-text-tertiary,inherit)}
#csb-bar .csb-sep{color:var(--color-token-text-tertiary,inherit);margin:0 6px}
#csb-bar .csb-warn{color:var(--color-token-editor-warning-foreground,#e25507)}
#csb-bar .csb-err{color:var(--color-token-editor-error-foreground,light-dark(#d92d20,#ff6b5e))}
`

  const esc = s => String(s).replace(/[&<>]/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;' })[c])
  const group = (label, value, unit, cls) =>
    `<span class="csb-l">${esc(label)}</span><span${cls ? ` class="${cls}"` : ''}>${esc(value)}</span>${unit ? `<span class="csb-l">${esc(unit)}</span>` : ''}`
  const join = items => items.join('<span class="csb-sep">·</span>')

  let lastHtml = ''
  function render() {
    const id = S.currentId
    if (!id) return
    const now = Date.now()
    const { streaming, speed, ttft, turnMs, totalMs, r } = compute(id, now)

    let ctx = NO_DATA
    let ctxCls = ''
    if (r?.ctx?.used != null && r.ctx.window > 0) {
      const pct = (r.ctx.used / r.ctx.window) * 100
      ctx = `${formatCount(r.ctx.used)}/${formatCount(r.ctx.window)} ${pct.toFixed(1)}%`
      if (pct >= CONTEXT_ERROR) ctxCls = 'csb-err'
      else if (pct >= CONTEXT_WARNING) ctxCls = 'csb-warn'
    }
    const t = r?.totals
    const hasCache = t && t.input > 0 && t.cached > 0
    const left = [
      group(streaming ? '实时 ' : '本轮 ', speed == null ? NO_DATA : Math.round(speed), speed == null ? '' : ' t/s'),
      group('首字 ', ttft == null ? NO_DATA : (ttft / 1000).toFixed(1), ttft == null ? '' : 's'),
      group('上下文 ', ctx, '', ctxCls),
      group('缓存命中 ', hasCache ? Math.round((t.cached / t.input) * 100) : NO_DATA, hasCache ? '%' : ''),
      group('token ', t ? formatTokensCn(t.total) : NO_DATA, ''),
    ]
    // 价格查不到时显示 $-（在 ~/.config/codex-session-bar/prices.json 补单价）
    left.push(`<span>$${typeof r?.cost === 'number' ? r.cost.toFixed(3) : NO_DATA}</span>`)
    const right = [
      group('本轮 ', turnMs == null ? NO_DATA : formatDuration(turnMs), ''),
      group('累计 ', turnMs == null && totalMs === 0 ? NO_DATA : formatDuration(totalMs), ''),
    ]
    const html = `<div class="csb-left">${join(left)}</div><div class="csb-right">${join(right)}</div>`
    if (html !== lastHtml) bar.innerHTML = lastHtml = html
  }

  let pending = false
  function schedule() {
    if (pending) return
    pending = true
    // 不用 requestAnimationFrame：窗口在后台时它不触发，对话 id 就报不上去
    setTimeout(() => {
      pending = false
      mount()
      render()
    }, 16)
  }

  function report(id) {
    try {
      window.__csbHost?.(JSON.stringify({ type: 'thread', id }))
    } catch {}
  }

  // 只在对话页显示：Codex 只给对话页的 portal 带 conversation id
  function mount() {
    const portals = document.querySelectorAll('[data-above-composer-portal][data-above-composer-conversation-id]')
    let portal = null
    for (const p of portals) if (p.isConnected && p.closest('[hidden],[inert]') === null) portal = p
    const id = portal?.dataset.aboveComposerConversationId ?? null
    if (id !== S.currentId) {
      S.currentId = id
      lastHtml = ''
      report(id)
    }
    if (!portal) {
      bar.remove()
      return
    }
    if (bar.parentElement !== portal) portal.appendChild(bar)
  }

  function start() {
    document.head.appendChild(style)
    new MutationObserver(schedule).observe(document.body, { childList: true, subtree: true })
    setInterval(() => {
      const live = S.currentId && S.live.get(S.currentId)
      if (live?.turn) schedule()
    }, REFRESH_MS)
    schedule()
  }

  if (document.body) start()
  else document.addEventListener('DOMContentLoaded', start, { once: true })
})()
