export class ApiError extends Error {
  constructor({ status, code, message, body, headers, rawText, url, durationMs }) {
    super(message || `HTTP ${status}`)
    this.name = 'ApiError'
    this.status = status
    this.code = code || 'request_failed'
    this.body = body
    this.headers = headers || {}
    this.rawText = rawText
    this.url = url
    this.durationMs = durationMs
  }
}

export function normalizeBaseUrl(baseUrl) {
  if (!baseUrl) return ''
  return String(baseUrl).trim().replace(/\/+$/, '')
}

export function isCrossOriginUrl(url) {
  if (!url || typeof window === 'undefined' || !window.location?.origin) return false
  try {
    const target = new URL(url, window.location.origin)
    return target.origin !== window.location.origin
  } catch {
    return false
  }
}

export function buildUrl(baseUrl, path, query) {
  const cleanBase = normalizeBaseUrl(baseUrl)
  const cleanPath = path.startsWith('/') ? path : `/${path}`
  const params = new URLSearchParams()
  if (query) {
    for (const [k, v] of Object.entries(query)) {
      if (v !== undefined && v !== null && v !== '') {
        params.set(k, String(v))
      }
    }
  }
  const qs = params.toString()
  return `${cleanBase}${cleanPath}${qs ? `?${qs}` : ''}`
}

export async function apiRequest({
  baseUrl = '',
  apiKey = '',
  method = 'GET',
  path,
  query,
  headers: customHeaders,
  body,
  timeoutMs = 15000,
  responseType = 'json',
  signal: externalSignal,
}) {
  const url = buildUrl(baseUrl, path, query)
  const controller = new AbortController()
  let timedOut = false
  const timer = setTimeout(() => {
    timedOut = true
    controller.abort()
  }, timeoutMs)
  const onExternalAbort = () => controller.abort()
  if (externalSignal) {
    if (externalSignal.aborted) {
      controller.abort()
    } else {
      externalSignal.addEventListener('abort', onExternalAbort, { once: true })
    }
  }
  const headers = {}

  if (body !== undefined) {
    headers['content-type'] = 'application/json'
  }
  if (apiKey && apiKey.trim()) {
    headers['authorization'] = `Bearer ${apiKey.trim()}`
  }
  if (customHeaders && typeof customHeaders === 'object') {
    for (const [k, v] of Object.entries(customHeaders)) {
      if (k && v !== undefined && v !== null && String(v).trim() !== '') {
        headers[k.toLowerCase()] = String(v)
      }
    }
  }

  const startedAt = performance.now()
  try {
    const response = await fetch(url, {
      method,
      headers,
      body: body !== undefined ? (typeof body === 'string' ? body : JSON.stringify(body)) : undefined,
      signal: controller.signal,
    })
    const durationMs = Math.round(performance.now() - startedAt)
    const contentType = response.headers.get('content-type') || ''
    const rawText = response.status === 204 ? '' : await response.text()

    let parsedBody = rawText
    if (responseType === 'json' && rawText) {
      if (contentType.includes('application/json') || rawText.trim().startsWith('{') || rawText.trim().startsWith('[')) {
        try {
          parsedBody = JSON.parse(rawText)
        } catch {
          parsedBody = rawText
        }
      }
    }

    const responseHeaders = Object.fromEntries(response.headers.entries())

    if (!response.ok) {
      const errObj = typeof parsedBody === 'object' && parsedBody !== null ? parsedBody : null
      throw new ApiError({
        status: response.status,
        code: errObj?.error || `http_${response.status}`,
        message: errObj?.message || (typeof parsedBody === 'string' && parsedBody) || response.statusText || `HTTP ${response.status}`,
        body: parsedBody,
        headers: responseHeaders,
        rawText,
        url,
        durationMs,
      })
    }

    return {
      status: response.status,
      headers: responseHeaders,
      data: parsedBody,
      rawText,
      durationMs,
      url,
    }
  } catch (err) {
    const durationMs = Math.round(performance.now() - startedAt)
    if (err instanceof ApiError) throw err
    if (err.name === 'AbortError') {
      throw new ApiError({
        status: 0,
        code: timedOut ? 'timeout' : 'aborted',
        message: timedOut ? `Request timed out after ${timeoutMs} ms` : 'Request was cancelled',
        durationMs,
      })
    }
    if (isCrossOriginUrl(url)) {
      const targetOrigin = new URL(url, window.location.origin).origin
      throw new ApiError({
        status: 0,
        code: 'cors_error',
        message: `Cross-origin request to ${targetOrigin} was blocked by browser CORS policy or is unreachable. The Erlang/OTP Cowboy backend does not emit CORS headers by default — use same-origin hosting, a reverse proxy, or leave Base URL blank for the Vite dev proxy.`,
        url,
        durationMs,
      })
    }
    throw new ApiError({
      status: 0,
      code: 'network_error',
      message: err.message || 'Network request failed (check backend availability or CORS)',
      url,
      durationMs,
    })
  } finally {
    clearTimeout(timer)
    if (externalSignal) {
      externalSignal.removeEventListener('abort', onExternalAbort)
    }
  }
}

export function createApiClient(getConfig) {
  const cfg = () => getConfig()

  return {
    getHealth(options = {}) {
      const { baseUrl, timeoutMs } = cfg()
      return apiRequest({ baseUrl, method: 'GET', path: '/health', timeoutMs, signal: options.signal })
    },

    getMetrics() {
      const { baseUrl, timeoutMs } = cfg()
      return apiRequest({ baseUrl, method: 'GET', path: '/metrics', timeoutMs, responseType: 'text' })
    },

    sendEvent(payload, { sync = false, deviceId = '' } = {}) {
      const { baseUrl, apiKey, timeoutMs } = cfg()
      const trimmedDeviceId = deviceId ? String(deviceId).trim() : ''
      const path = trimmedDeviceId ? `/v3/notification/${encodeURIComponent(trimmedDeviceId)}` : '/v3/notification'
      const isSync = Boolean(trimmedDeviceId) || Boolean(sync)
      return apiRequest({
        baseUrl,
        apiKey,
        method: 'POST',
        path,
        query: !trimmedDeviceId && sync ? { sync: 'true' } : undefined,
        body: payload,
        // Backend SYNC_TIMEOUT_MS is 30000 ms
        timeoutMs: isSync ? Math.max(timeoutMs, 35000) : timeoutMs,
      })
    },

    registerToken(payload) {
      const { baseUrl, apiKey, timeoutMs } = cfg()
      return apiRequest({
        baseUrl,
        apiKey,
        method: 'POST',
        path: '/v1/tokens',
        body: payload,
        timeoutMs,
      })
    },

    unregisterToken(payload) {
      const { baseUrl, apiKey, timeoutMs } = cfg()
      return apiRequest({
        baseUrl,
        apiKey,
        method: 'DELETE',
        path: '/v1/tokens',
        body: payload,
        timeoutMs,
      })
    },

    executeRaw({ method, path, query, headers, body, responseType = 'json' }) {
      const { baseUrl, apiKey, timeoutMs } = cfg()
      return apiRequest({
        baseUrl,
        apiKey,
        method,
        path,
        query,
        headers,
        body,
        responseType,
        timeoutMs:
          path.includes('/v3/notification/') || (path.includes('/v3/notification') && query?.sync)
            ? Math.max(timeoutMs, 35000)
            : timeoutMs,
      })
    },
  }
}
