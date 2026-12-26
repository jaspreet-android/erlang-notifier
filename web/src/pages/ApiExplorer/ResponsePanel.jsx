import { useState } from 'react'
import { Check, Code2, Copy } from 'lucide-react'
import { Alert } from '../../components/ui/Alert'
import { Badge } from '../../components/ui/Badge'
import { Button } from '../../components/ui/Button'
import { Card, CardContent, CardHeader, CardTitle } from '../../components/ui/Card'
import { EmptyState } from '../../components/ui/EmptyState'
import { maskToken } from '../../utils/tokenMask'
import { HighlightedCode } from './JsonHighlight'

const HTTP_STATUS_TEXT = {
  200: 'OK',
  201: 'Created',
  202: 'Accepted',
  204: 'No Content',
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  409: 'Conflict',
  410: 'Gone',
  429: 'Too Many Requests',
  500: 'Internal Server Error',
  501: 'Not Implemented',
  502: 'Bad Gateway',
  503: 'Service Unavailable',
  504: 'Gateway Timeout',
}

function statusBadgeVariant(status) {
  if (status >= 200 && status < 300) return 'success'
  if (status >= 400 && status < 500) return 'warning'
  if (status >= 500 || status === 0) return 'danger'
  return 'neutral'
}

function formatBytes(bytes) {
  if (!bytes) return '0 B'
  if (bytes < 1024) return `${bytes} B`
  return `${(bytes / 1024).toFixed(1)} KB`
}

export function ResponsePanel({ responseState, responseType = 'json', compactEmpty = false }) {
  const [activeTab, setActiveTab] = useState('body')
  const [copied, setCopied] = useState(false)

  const headersEntries = Object.entries(responseState?.headers || {})
  const hasBody =
    responseState?.rawText !== undefined
      ? responseState.rawText !== ''
      : responseState?.data !== undefined && responseState?.data !== null && responseState?.data !== ''

  const bodyValue = !responseState
    ? ''
    : !hasBody
      ? '(empty body)'
      : responseType === 'text'
        ? responseState.rawText || String(responseState.data ?? '')
        : responseState.data !== undefined && responseState.data !== ''
          ? responseState.data
          : responseState.rawText || ''

  const copyText = typeof bodyValue === 'string' ? bodyValue : JSON.stringify(bodyValue, null, 2)
  const byteSize = responseState?.rawText ? new Blob([responseState.rawText]).size : 0
  const results = Array.isArray(responseState?.data?.results) ? responseState.data.results : null

  async function handleCopy() {
    if (!responseState) return
    try {
      await navigator.clipboard.writeText(copyText)
      setCopied(true)
      setTimeout(() => setCopied(false), 1500)
    } catch {
      // clipboard unavailable
    }
  }

  const statusLabel = responseState?.status
    ? `${responseState.status}${HTTP_STATUS_TEXT[responseState.status] ? ` ${HTTP_STATUS_TEXT[responseState.status]}` : ''}`
    : 'Network Error'

  return (
    <Card className="flex flex-col">
      <CardHeader
        className="bg-slate-50/60"
        actions={
          responseState ? (
            <div className="flex flex-wrap items-center gap-2">
              <Badge variant={statusBadgeVariant(responseState.status)} dot>
                {statusLabel}
              </Badge>
              {responseState.durationMs !== undefined ? (
                <span className="rounded-md border border-slate-200 bg-white px-2 py-0.5 font-mono text-[11px] text-slate-600">
                  {responseState.durationMs} ms
                </span>
              ) : null}
              <span className="rounded-md border border-slate-200 bg-white px-2 py-0.5 font-mono text-[11px] text-slate-600">
                {formatBytes(byteSize)}
              </span>
              <Button type="button" variant="secondary" size="sm" onClick={handleCopy}>
                {copied ? <Check className="h-3.5 w-3.5 text-emerald-600" /> : <Copy className="h-3.5 w-3.5" />}
                {copied ? 'Copied' : 'Copy'}
              </Button>
            </div>
          ) : null
        }
      >
        <div className="flex items-center gap-2">
          <CardTitle>Response</CardTitle>
          {responseState?.url ? (
            <span className="hidden truncate font-mono text-xs text-slate-500 sm:inline">
              {responseState.url}
            </span>
          ) : null}
        </div>
      </CardHeader>

      <CardContent className="space-y-4">
        {!responseState ? (
          <div className={compactEmpty ? 'py-6' : 'py-10'}>
            <EmptyState
              icon={Code2}
              title="Ready to execute"
              description="Send the request to inspect the HTTP status, response time, headers, and formatted body."
            />
          </div>
        ) : (
          <>
            {!responseState.ok ? (
              <Alert
                variant="error"
                title={`Request failed (${responseState.status || responseState.code || 'error'})`}
              >
                {responseState.message}
              </Alert>
            ) : null}

            {results ? (
              <div>
                <div className="mb-2 flex items-center justify-between">
                  <span className="text-xs font-semibold text-slate-700">Per-Device Delivery Results</span>
                  <span className="text-xs text-slate-500">{results.length} recipient(s)</span>
                </div>
                <div className="overflow-x-auto rounded-lg border border-slate-200">
                  <table className="w-full text-left text-xs">
                    <thead className="bg-slate-50 text-slate-500">
                      <tr>
                        <th className="px-3 py-2 font-medium">Token</th>
                        <th className="px-3 py-2 font-medium">Provider</th>
                        <th className="px-3 py-2 font-medium">Status</th>
                        <th className="px-3 py-2 font-medium">Detail</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-slate-100 bg-white">
                      {results.map((r, idx) => (
                        <tr key={idx}>
                          <td className="px-3 py-2 font-mono text-slate-700">{maskToken(r.token)}</td>
                          <td className="px-3 py-2 font-mono text-slate-600">{r.provider}</td>
                          <td className="px-3 py-2">
                            <Badge variant={r.status === 'ok' ? 'success' : 'danger'}>{r.status}</Badge>
                          </td>
                          <td className="px-3 py-2 font-mono text-slate-600">{r.detail || '—'}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              </div>
            ) : null}

            {/* Response Tabs: Body vs Headers */}
            <div className="space-y-3">
              <div className="flex items-center justify-between border-b border-slate-200">
                <div className="flex gap-1">
                  <button
                    type="button"
                    onClick={() => setActiveTab('body')}
                    className={`cursor-pointer border-b-2 px-3 py-2 text-xs font-medium transition-colors ${
                      activeTab === 'body'
                        ? 'border-slate-900 text-slate-900'
                        : 'border-transparent text-slate-500 hover:text-slate-800'
                    }`}
                  >
                    Body {responseType === 'text' ? '(text/plain)' : hasBody ? '(JSON)' : '(Empty)'}
                  </button>
                  <button
                    type="button"
                    onClick={() => setActiveTab('headers')}
                    className={`cursor-pointer border-b-2 px-3 py-2 text-xs font-medium transition-colors ${
                      activeTab === 'headers'
                        ? 'border-slate-900 text-slate-900'
                        : 'border-transparent text-slate-500 hover:text-slate-800'
                    }`}
                  >
                    Headers ({headersEntries.length})
                  </button>
                </div>
              </div>

              {activeTab === 'body' ? (
                <HighlightedCode
                  value={bodyValue}
                  mode={hasBody && responseType === 'json' ? 'json' : 'text'}
                  maxHeight="max-h-[30rem]"
                />
              ) : headersEntries.length === 0 ? (
                <p className="py-4 text-xs text-slate-400">No response headers available.</p>
              ) : (
                <div className="overflow-x-auto rounded-lg border border-slate-200">
                  <table className="min-w-full divide-y divide-slate-200 text-xs">
                    <thead className="bg-slate-50 text-slate-500">
                      <tr>
                        <th className="px-3 py-2 text-left font-medium">Header</th>
                        <th className="px-3 py-2 text-left font-medium">Value</th>
                      </tr>
                    </thead>
                    <tbody className="divide-y divide-slate-100 bg-white">
                      {headersEntries.map(([k, v]) => (
                        <tr key={k}>
                          <td className="whitespace-nowrap px-3 py-2 font-mono font-medium text-slate-700">{k}</td>
                          <td className="px-3 py-2 font-mono text-slate-600 break-all">{v}</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </div>
          </>
        )}
      </CardContent>
    </Card>
  )
}
