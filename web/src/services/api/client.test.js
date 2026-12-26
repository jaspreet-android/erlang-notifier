import { afterEach, describe, expect, it, vi } from 'vitest'
import { ApiError, apiRequest, buildUrl, createApiClient, isCrossOriginUrl, normalizeBaseUrl } from './client'

describe('normalizeBaseUrl', () => {
  it('handles empty values and strips trailing slashes', () => {
    expect(normalizeBaseUrl()).toBe('')
    expect(normalizeBaseUrl('')).toBe('')
    expect(normalizeBaseUrl('  http://localhost:8080///  ')).toBe('http://localhost:8080')
  })
})

describe('isCrossOriginUrl', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
  })

  it('detects cross-origin URLs relative to window.location.origin', () => {
    vi.stubGlobal('window', { location: { origin: 'http://localhost:5174' } })

    expect(isCrossOriginUrl('')).toBe(false)
    expect(isCrossOriginUrl('/v3/notification')).toBe(false)
    expect(isCrossOriginUrl('http://localhost:5174')).toBe(false)
    expect(isCrossOriginUrl('http://localhost:5174/health')).toBe(false)
    expect(isCrossOriginUrl('http://localhost:8081')).toBe(true)
    expect(isCrossOriginUrl('https://api.example.com')).toBe(true)
    expect(isCrossOriginUrl('http://[::1')).toBe(false)
  })
})

describe('buildUrl', () => {
  it('builds relative URLs when baseUrl is empty', () => {
    expect(buildUrl('', '/health')).toBe('/health')
    expect(buildUrl('', 'v3/notification')).toBe('/v3/notification')
  })

  it('combines baseUrl, path, and query parameters', () => {
    expect(buildUrl('http://localhost:8080/', 'v3/notification', { sync: 'true' })).toBe(
      'http://localhost:8080/v3/notification?sync=true'
    )
  })

  it('omits undefined, null, and empty string query values', () => {
    expect(
      buildUrl('https://api.example.com', '/v1/tokens', {
        a: '1',
        b: undefined,
        c: null,
        d: '',
        e: 0,
      })
    ).toBe('https://api.example.com/v1/tokens?a=1&e=0')
  })
})

describe('apiRequest', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
    vi.useRealTimers()
  })

  it('attaches authorization header when apiKey is provided', async () => {
    const fetchMock = vi.fn().mockResolvedValue({
      ok: true,
      status: 200,
      headers: new Headers({ 'content-type': 'application/json' }),
      text: async () => JSON.stringify({ status: 'ok' }),
    })
    vi.stubGlobal('fetch', fetchMock)

    const res = await apiRequest({
      baseUrl: 'http://localhost:8080',
      apiKey: 'secret-key',
      method: 'POST',
      path: '/v3/notification',
      query: { sync: 'true' },
      body: { type: 'data' },
    })

    expect(fetchMock).toHaveBeenCalledTimes(1)
    const [url, init] = fetchMock.mock.calls[0]
    expect(url).toBe('http://localhost:8080/v3/notification?sync=true')
    expect(init.headers.authorization).toBe('Bearer secret-key')
    expect(init.headers['content-type']).toBe('application/json')
    expect(res.data).toEqual({ status: 'ok' })
  })

  it('handles 204 No Content without reading response body', async () => {
    const textSpy = vi.fn()
    const fetchMock = vi.fn().mockResolvedValue({
      ok: true,
      status: 204,
      headers: new Headers(),
      text: textSpy,
    })
    vi.stubGlobal('fetch', fetchMock)

    const res = await apiRequest({
      method: 'DELETE',
      path: '/v1/tokens',
      body: { user_id: 'u1', token: 't1' },
    })

    expect(res.status).toBe(204)
    expect(res.data).toBe('')
    expect(res.rawText).toBe('')
    expect(textSpy).not.toHaveBeenCalled()
  })

  it('parses non-2xx JSON and text responses into ApiError', async () => {
    const fetchMock = vi
      .fn()
      .mockResolvedValueOnce({
        ok: false,
        status: 400,
        statusText: 'Bad Request',
        headers: new Headers({ 'content-type': 'application/json' }),
        text: async () => JSON.stringify({ error: 'invalid_request', message: 'user_id is required' }),
      })
      .mockResolvedValueOnce({
        ok: false,
        status: 502,
        statusText: 'Bad Gateway',
        headers: new Headers({ 'content-type': 'text/plain' }),
        text: async () => 'Upstream unavailable',
      })
    vi.stubGlobal('fetch', fetchMock)

    await expect(apiRequest({ method: 'POST', path: '/v1/tokens', body: {} })).rejects.toMatchObject({
      name: 'ApiError',
      status: 400,
      code: 'invalid_request',
      message: 'user_id is required',
      body: { error: 'invalid_request', message: 'user_id is required' },
    })

    await expect(apiRequest({ method: 'GET', path: '/health' })).rejects.toMatchObject({
      name: 'ApiError',
      status: 502,
      code: 'http_502',
      message: 'Upstream unavailable',
      body: 'Upstream unavailable',
    })
  })

  it('throws timeout ApiError when request exceeds timeoutMs', async () => {
    vi.useFakeTimers()
    const fetchMock = vi.fn((_url, init) => {
      return new Promise((_resolve, reject) => {
        init.signal.addEventListener('abort', () => {
          reject(Object.assign(new Error('Aborted'), { name: 'AbortError' }))
        })
      })
    })
    vi.stubGlobal('fetch', fetchMock)

    const promise = apiRequest({ path: '/health', timeoutMs: 250 }).catch((err) => err)
    await vi.advanceTimersByTimeAsync(250)
    const err = await promise

    expect(err).toBeInstanceOf(ApiError)
    expect(err.status).toBe(0)
    expect(err.code).toBe('timeout')
    expect(err.message).toBe('Request timed out after 250 ms')
  })

  it('throws aborted ApiError when cancelled via external AbortController', async () => {
    const fetchMock = vi.fn((_url, init) => {
      return new Promise((_resolve, reject) => {
        init.signal.addEventListener('abort', () => {
          reject(Object.assign(new Error('Aborted'), { name: 'AbortError' }))
        })
      })
    })
    vi.stubGlobal('fetch', fetchMock)

    const controller = new AbortController()
    const promise = apiRequest({ path: '/health', timeoutMs: 5000, signal: controller.signal }).catch((err) => err)
    controller.abort()
    const err = await promise

    expect(err).toBeInstanceOf(ApiError)
    expect(err.status).toBe(0)
    expect(err.code).toBe('aborted')
    expect(err.message).toBe('Request was cancelled')
  })

  it('throws cors_error when a cross-origin fetch fails with network error', async () => {
    vi.stubGlobal('window', { location: { origin: 'http://localhost:5174' } })
    const fetchMock = vi.fn().mockRejectedValue(new TypeError('Failed to fetch'))
    vi.stubGlobal('fetch', fetchMock)

    await expect(
      apiRequest({ baseUrl: 'http://localhost:8081', path: '/health' })
    ).rejects.toMatchObject({
      name: 'ApiError',
      status: 0,
      code: 'cors_error',
      url: 'http://localhost:8081/health',
    })
  })
})

describe('createApiClient', () => {
  afterEach(() => {
    vi.unstubAllGlobals()
    vi.useRealTimers()
  })

  it('uses relative same-origin API paths when baseUrl is empty', async () => {
    const fetchMock = vi.fn().mockResolvedValue({
      ok: true,
      status: 200,
      headers: new Headers({ 'content-type': 'application/json' }),
      text: async () => JSON.stringify({ status: 'ok' }),
    })
    vi.stubGlobal('fetch', fetchMock)

    const client = createApiClient(() => ({
      baseUrl: '',
      apiKey: '',
      timeoutMs: 15000,
    }))

    await client.getHealth()
    await client.registerToken({ user_id: 'u1', token: 't1', platform: 'web' })

    expect(fetchMock).toHaveBeenNthCalledWith(1, '/health', expect.any(Object))
    expect(fetchMock).toHaveBeenNthCalledWith(2, '/v1/tokens', expect.any(Object))
  })

  it('enforces at least 35000 ms timeout for synchronous sendEvent requests', async () => {
    vi.useFakeTimers()
    const fetchMock = vi.fn((_url, init) => {
      return new Promise((_resolve, reject) => {
        init.signal.addEventListener('abort', () => {
          reject(Object.assign(new Error('Aborted'), { name: 'AbortError' }))
        })
      })
    })
    vi.stubGlobal('fetch', fetchMock)

    const client = createApiClient(() => ({
      baseUrl: '',
      apiKey: 'secret',
      timeoutMs: 5000,
    }))

    let settled = false
    const promise = client
      .sendEvent({ service: 'fcm', alert: { title: 'Hi' } }, { sync: true })
      .catch((err) => {
        settled = true
        return err
      })

    expect(fetchMock).toHaveBeenCalledWith('/v3/notification?sync=true', expect.any(Object))
    await vi.advanceTimersByTimeAsync(5000)
    expect(settled).toBe(false)

    await vi.advanceTimersByTimeAsync(30000)
    const err = await promise
    expect(settled).toBe(true)
    expect(err).toBeInstanceOf(ApiError)
    expect(err.code).toBe('timeout')
    expect(err.message).toBe('Request timed out after 35000 ms')
  })
})
