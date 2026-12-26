import { BrowserRouter, Link, Route, Routes } from 'react-router-dom'
import { AlertTriangle, ArrowLeft } from 'lucide-react'
import { BackendConnectionProvider } from './context/BackendConnectionProvider'
import { ConsoleLayout } from './layouts/ConsoleLayout'
import { DashboardPage } from './pages/Dashboard/DashboardPage'
import { ApiEndpointTesterPage, ApiExplorerPage } from './pages/ApiExplorer/ApiExplorerPage'
import { Card, CardContent } from './components/ui/Card'
import { EmptyState } from './components/ui/EmptyState'
import { Button } from './components/ui/Button'

function NotFoundPage() {
  return (
    <Card>
      <CardContent className="py-10">
        <EmptyState
          icon={AlertTriangle}
          title="Page not found"
          description="The requested console route does not exist."
          action={
            <Link to="/">
              <Button variant="primary" size="sm">
                <ArrowLeft className="h-4 w-4" />
                Back to Dashboard
              </Button>
            </Link>
          }
        />
      </CardContent>
    </Card>
  )
}

export default function App() {
  return (
    <BrowserRouter>
      <BackendConnectionProvider>
        <Routes>
          <Route element={<ConsoleLayout />}>
            <Route path="/" element={<DashboardPage />} />
            <Route path="/api-explorer" element={<ApiExplorerPage />} />
            <Route path="/api-explorer/health" element={<ApiEndpointTesterPage key="GET /health" endpointId="GET /health" />} />
            <Route path="/api-explorer/metrics" element={<ApiEndpointTesterPage key="GET /metrics" endpointId="GET /metrics" />} />
            <Route path="/api-explorer/notifications" element={<ApiEndpointTesterPage key="POST /v3/notification" endpointId="POST /v3/notification" />} />
            <Route path="/api-explorer/tokens/register" element={<ApiEndpointTesterPage key="POST /v1/tokens" endpointId="POST /v1/tokens" />} />
            <Route path="/api-explorer/tokens/unregister" element={<ApiEndpointTesterPage key="DELETE /v1/tokens" endpointId="DELETE /v1/tokens" />} />
            <Route path="*" element={<NotFoundPage />} />
          </Route>
        </Routes>
      </BackendConnectionProvider>
    </BrowserRouter>
  )
}
