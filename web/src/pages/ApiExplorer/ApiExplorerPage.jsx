import { useState } from 'react'
import { Link, Navigate } from 'react-router-dom'
import { ArrowLeft, ArrowRight, Play } from 'lucide-react'
import { Badge } from '../../components/ui/Badge'
import { Button } from '../../components/ui/Button'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '../../components/ui/Card'
import { useBackendConnection } from '../../hooks/useBackendConnection'
import { API_ENDPOINTS, methodBadgeVariant } from './endpoints'
import { EventsBuilderForm } from './EventsBuilderForm'
import { ResponsePanel } from './ResponsePanel'
import { RegisterTokenForm, UnregisterTokenForm } from './TokensForms'

export function ApiExplorerPage() {
  return (
    <div className="space-y-6">
      <Card>
        <CardHeader>
          <CardTitle>API Testing Dashboard</CardTitle>
          <CardDescription>
            Select a REST endpoint below to open its dedicated testing console, configure parameters, execute live
            requests, and inspect the response.
          </CardDescription>
        </CardHeader>
      </Card>

      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
        {API_ENDPOINTS.map((ep) => (
          <Link
            key={ep.id}
            to={ep.route}
            className="group block rounded-xl focus:outline-none focus:ring-2 focus:ring-slate-900 focus:ring-offset-2"
          >
            <Card className="flex h-full flex-col justify-between transition-all group-hover:border-slate-300 group-hover:shadow-md">
              <CardHeader>
                <div className="mb-2.5 flex items-center justify-between gap-2">
                  <div className="flex items-center gap-2">
                    <Badge variant={methodBadgeVariant(ep.method)}>{ep.method}</Badge>
                    <span className="font-mono text-sm font-semibold text-slate-900">{ep.path}</span>
                  </div>
                  <span className="rounded-md bg-slate-100 px-2 py-0.5 text-[11px] font-medium text-slate-600">
                    {ep.category}
                  </span>
                </div>
                <CardDescription>{ep.description}</CardDescription>
              </CardHeader>
              <CardContent className="pt-0">
                <div className="flex items-center justify-between rounded-lg border border-slate-200 bg-slate-50 px-3 py-2 text-xs font-medium text-slate-700 transition-colors group-hover:bg-slate-900 group-hover:text-white">
                  <span>Open Tester</span>
                  <ArrowRight className="h-3.5 w-3.5" />
                </div>
              </CardContent>
            </Card>
          </Link>
        ))}
      </div>
    </div>
  )
}

export function ApiEndpointTesterPage({ endpointId }) {
  const { api, baseUrl } = useBackendConnection()
  const [executing, setExecuting] = useState(false)
  const [responseState, setResponseState] = useState(null)

  const activeEndpoint = API_ENDPOINTS.find((ep) => ep.id === endpointId)
  if (!activeEndpoint) {
    return <Navigate to="/api-explorer" replace />
  }

  async function runRequest(fn) {
    setExecuting(true)
    try {
      const res = await fn()
      setResponseState({
        ok: true,
        status: res.status,
        durationMs: res.durationMs,
        url: res.url,
        headers: res.headers,
        data: res.data,
        rawText: res.rawText,
      })
    } catch (err) {
      setResponseState({
        ok: false,
        status: err.status || 0,
        code: err.code,
        message: err.message,
        durationMs: err.durationMs,
        url: err.url,
        headers: err.headers || {},
        data: err.body !== undefined ? err.body : err.rawText || '',
        rawText: err.rawText,
      })
    } finally {
      setExecuting(false)
    }
  }

  const isGetEndpoint = activeEndpoint.method === 'GET'
  const targetDisplay = `${baseUrl || ''}${activeEndpoint.path}`

  return (
    <div className="space-y-5">
      <div className="flex flex-wrap items-center justify-between gap-3 rounded-xl border border-slate-200 bg-white px-4 py-3 shadow-xs">
        <div className="flex flex-wrap items-center gap-3">
          <Link to="/api-explorer">
            <Button type="button" variant="secondary" size="sm">
              <ArrowLeft className="h-4 w-4" />
              Back
            </Button>
          </Link>
          <div className="flex items-center gap-2.5">
            <Badge variant={methodBadgeVariant(activeEndpoint.method)}>{activeEndpoint.method}</Badge>
            <h2 className="font-mono text-base font-semibold text-slate-900">{activeEndpoint.path}</h2>
          </div>
        </div>
        <p className="text-xs text-slate-500">{activeEndpoint.description}</p>
      </div>

      {isGetEndpoint ? (
        <div className="space-y-5">
          <Card>
            <CardContent className="flex flex-col gap-3 py-4 sm:flex-row sm:items-center sm:justify-between">
              <div className="flex min-w-0 flex-1 items-center gap-2.5 rounded-lg border border-slate-200 bg-slate-50 px-3 py-2">
                <Badge variant={methodBadgeVariant(activeEndpoint.method)}>{activeEndpoint.method}</Badge>
                <span className="truncate font-mono text-xs text-slate-700">{targetDisplay}</span>
              </div>
              <Button
                type="button"
                disabled={executing}
                onClick={() =>
                  runRequest(() => (activeEndpoint.id === 'GET /health' ? api.getHealth() : api.getMetrics()))
                }
                className="shrink-0"
              >
                <Play className="h-4 w-4" />
                {executing ? 'Executing…' : `Execute ${activeEndpoint.method} ${activeEndpoint.path}`}
              </Button>
            </CardContent>
          </Card>

          <ResponsePanel
            responseState={responseState}
            responseType={activeEndpoint.responseType}
            compactEmpty
          />
        </div>
      ) : (
        <div className="grid items-start gap-6 lg:grid-cols-12">
          <div className={activeEndpoint.id === 'POST /v3/notification' ? 'lg:col-span-7' : 'lg:col-span-6'}>
            {activeEndpoint.id === 'POST /v3/notification' ? (
              <EventsBuilderForm
                executing={executing}
                onExecute={({ payload, sync, deviceId }) => runRequest(() => api.sendEvent(payload, { sync, deviceId }))}
              />
            ) : null}

            {activeEndpoint.id === 'POST /v1/tokens' ? (
              <RegisterTokenForm
                executing={executing}
                onExecute={(payload) => runRequest(() => api.registerToken(payload))}
              />
            ) : null}

            {activeEndpoint.id === 'DELETE /v1/tokens' ? (
              <UnregisterTokenForm
                executing={executing}
                onExecute={(payload) => runRequest(() => api.unregisterToken(payload))}
              />
            ) : null}
          </div>

          <div className={activeEndpoint.id === 'POST /v3/notification' ? 'lg:col-span-5 lg:sticky lg:top-20' : 'lg:col-span-6'}>
            <ResponsePanel responseState={responseState} responseType={activeEndpoint.responseType} />
          </div>
        </div>
      )}
    </div>
  )
}
