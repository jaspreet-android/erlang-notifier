export function validateEventForm({ type, payload, deviceId = '', idError = null, ttlError = null }) {
  if (idError) return idError
  if (ttlError) return ttlError
  const hasDeviceId = Boolean(deviceId && String(deviceId).trim())
  if (hasDeviceId) {
    if (!payload?.service) {
      return 'Device-specific requests (/v3/notification/:device_id) require a top-level service.'
    }
  } else {
    const hasUsers = Boolean(payload?.user_id || payload?.user_ids?.length)
    const hasTokens = Boolean(payload?.tokens?.length)
    if (!hasUsers && !hasTokens) {
      return 'Provide at least one device token or user_id/user_ids.'
    }
  }
  if (type === 'notification' && !payload?.alert?.title && !payload?.alert?.body) {
    return 'Visible notifications require at least an alert title or body.'
  }
  if (type !== 'voip' && (payload?.service === 'apns_voip' || payload?.tokens?.some((t) => t.provider === 'apns_voip'))) {
    return 'apns_voip provider is only supported for Incoming Call (VoIP) events.'
  }
  return null
}
