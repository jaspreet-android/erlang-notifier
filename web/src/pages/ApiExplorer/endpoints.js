export const API_ENDPOINTS = [
  {
    id: 'GET /health',
    route: '/api-explorer/health',
    method: 'GET',
    path: '/health',
    category: 'System',
    description: 'Check gateway health and component status',
    responseType: 'json',
  },
  {
    id: 'GET /metrics',
    route: '/api-explorer/metrics',
    method: 'GET',
    path: '/metrics',
    category: 'Observability',
    description: 'View Prometheus metrics',
    responseType: 'text',
  },
  {
    id: 'POST /v3/notification',
    route: '/api-explorer/notifications',
    method: 'POST',
    path: '/v3/notification',
    category: 'Notifications',
    description: 'Send unified push notifications (collection or :device_id)',
    responseType: 'json',
  },
  {
    id: 'POST /v1/tokens',
    route: '/api-explorer/tokens/register',
    method: 'POST',
    path: '/v1/tokens',
    category: 'Tokens',
    description: 'Register or refresh a device token',
    responseType: 'json',
  },
  {
    id: 'DELETE /v1/tokens',
    route: '/api-explorer/tokens/unregister',
    method: 'DELETE',
    path: '/v1/tokens',
    category: 'Tokens',
    description: 'Unregister a device token',
    responseType: 'json',
  },
]

export function methodBadgeVariant(method) {
  switch (method) {
    case 'GET':
      return 'info'
    case 'POST':
      return 'success'
    case 'DELETE':
      return 'danger'
    default:
      return 'neutral'
  }
}
