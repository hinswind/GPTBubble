// Read only the active desktop usage query. No cache invalidation, UI navigation,
// credentials, or persistent hooks. Return only fields used by the quota bar.
function readDesktopQuota(stampOnly) {
  if (window.top !== window) return null;
  const start = window.__codexRoot?._internalRoot?.current;
  if (!start) return null;
  const queue = [start];
  let client;
  for (let i = 0; i < queue.length && i < 120 && !client; i++) {
    const node = queue[i], props = node.memoizedProps;
    client = [props?.client, props?.value, props?.queryClient].find(
      c => typeof c?.getQueryCache === 'function' && typeof c.getQueryData === 'function'
    );
    if (node.child) queue.push(node.child);
    if (node.sibling) queue.push(node.sibling);
  }
  if (!client) return null;
  const cache = client.getQueryCache();
  // Other rate-limit-status queries include per-message promotions and are
  // never eligible, even when they happen to be active.
  const active = () => cache.findAll({queryKey:['rate-limit-status']}).filter(q =>
    q.queryKey.length === 3 && q.isActive() && typeof q.options.queryFn === 'function' &&
    (q.state.data?.rate_limit?.primary_window || q.state.data?.rate_limit?.secondary_window)
  );
  const matches = active();
  if (matches.length !== 1) return null;
  const q = matches[0];
  // The bar's normal page check can detect desktop-side query updates
  // without registering a long-lived listener or performing a network read.
  if (stampOnly) return Number.isSafeInteger(q.state.dataUpdatedAt) ? q.state.dataUpdatedAt : 0;
  return fetchQuota();
  async function fetchQuota() {
    const controller = new AbortController();
    let timer;
    try {
      const timeout = new Promise(resolve => {
        timer = setTimeout(() => { controller.abort(); resolve(null); }, 8000);
      });
      // Join an in-flight request without cancelling it. Otherwise perform a
      // fresh read even if the client considers a push-based cache permanently fresh.
      const pending = q.state.fetchStatus === 'fetching' && q.promise
        ? q.promise
        : q.options.queryFn({client, queryKey:q.queryKey, meta:q.meta, signal:controller.signal});
      const data = await Promise.race([pending,timeout]);
      const live = active();
      if (!data || live.length !== 1 || live[0] !== q) return null;
      if (data.account_id && q.state.data.account_id && data.account_id !== q.state.data.account_id) return null;
      const limit = w => {
        if (!w || !Number.isFinite(w.used_percent) || !(w.limit_window_seconds > 0)) return null;
        return {usedPercent:w.used_percent, windowDurationMins:Math.round(w.limit_window_seconds/60),
          resetsAt:Number.isSafeInteger(w.reset_at) ? w.reset_at : 0};
      };
      const credits = data.credits;
      const resets = data.rate_limit_reset_credits;
      const count = resets?.available_count;
      const balance = String(credits?.balance ?? '').trim();
      const details = Array.isArray(resets?.credits) ? resets.credits : [];
      return {
        rateLimits:{
          primary:limit(data.rate_limit?.primary_window),
          secondary:limit(data.rate_limit?.secondary_window),
          credits:{unlimited:credits?.unlimited === true,
            balance:/^\d{1,32}(?:\.\d{1,32})?$/.test(balance) ? balance : null}
        },
        rateLimitResetCredits:{
          availableCount:Number.isSafeInteger(count) && count >= 0 ? count : null,
          credits:details.slice(0,128).filter(c => (!c?.status || c.status==='available') &&
            Number.isSafeInteger(c?.expires_at)).map(c => ({expiresAt:c.expires_at}))
        }
      };
    } finally {
      clearTimeout(timer);
    }
  }
}
