export const DEFAULT_API_BASE_URL = import.meta.env.VITE_API_BASE_URL || ''

export const STORAGE_KEYS = {
  API_BASE_URL: 'erlang_notifier_api_base_url',
  REQUEST_TIMEOUT_MS: 'erlang_notifier_request_timeout_ms',
  AUTO_REFRESH_HEALTH: 'erlang_notifier_auto_refresh_health',
  API_KEY_SESSION: 'erlang_notifier_api_key_session',
}

export const EVENT_TYPES = ['notification', 'data', 'voip']
export const PROVIDERS = ['fcm', 'apns_voip']
export const PLATFORMS = ['android', 'ios', 'web', 'unknown']
export const PRIORITIES = ['high', 'normal']

export const BACKEND_ENDPOINTS = [
  { method: 'GET', path: '/health', description: 'Liveness and component status' },
  { method: 'GET', path: '/metrics', description: 'Prometheus text-exposition metrics' },
  { method: 'POST', path: '/v3/notification', description: 'Send unified notification, data, or VoIP push (?sync=true supported)' },
  { method: 'POST', path: '/v3/notification/:device_id', description: 'Send synchronous push to a single device token (MongooseIM v3)' },
  { method: 'POST', path: '/v1/tokens', description: 'Register or refresh device token' },
  { method: 'DELETE', path: '/v1/tokens', description: 'Unregister device token' },
]
