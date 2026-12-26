import { describe, expect, it } from 'vitest'
import { validateEventForm } from './validateEventForm'

describe('validateEventForm', () => {
  const tokenRecipient = [{ token: 'FCM_TOKEN', platform: 'android', provider: 'fcm' }]

  it('returns idError or ttlError when present', () => {
    expect(
      validateEventForm({
        type: 'notification',
        payload: { tokens: tokenRecipient, alert: { title: 'Hi' } },
        idError: 'Event ID too long',
      })
    ).toBe('Event ID too long')

    expect(
      validateEventForm({
        type: 'notification',
        payload: { tokens: tokenRecipient, alert: { title: 'Hi' } },
        ttlError: 'Invalid TTL',
      })
    ).toBe('Invalid TTL')
  })

  it('requires at least one token or user_id/user_ids', () => {
    expect(
      validateEventForm({
        type: 'notification',
        payload: { alert: { title: 'Hi' } },
      })
    ).toBe('Provide at least one device token or user_id/user_ids.')
  })

  it('accepts notification with only a title', () => {
    expect(
      validateEventForm({
        type: 'notification',
        payload: { tokens: tokenRecipient, alert: { title: 'Only title' } },
      })
    ).toBeNull()
  })

  it('accepts notification with only a body', () => {
    expect(
      validateEventForm({
        type: 'notification',
        payload: { user_id: 'user-1', alert: { body: 'Only body' } },
      })
    ).toBeNull()
  })

  it('rejects notification with neither title nor body', () => {
    expect(
      validateEventForm({
        type: 'notification',
        payload: { tokens: tokenRecipient },
      })
    ).toBe('Visible notifications require at least an alert title or body.')
  })

  it('allows data events without alert fields and rejects apns_voip on non-voip', () => {
    expect(
      validateEventForm({
        type: 'data',
        payload: { service: 'fcm', tokens: tokenRecipient, data: { action: 'sync' } },
      })
    ).toBeNull()

    expect(
      validateEventForm({
        type: 'notification',
        payload: {
          tokens: [{ token: 't1', platform: 'ios', provider: 'apns_voip' }],
          alert: { title: 'Hi' },
        },
      })
    ).toBe('apns_voip provider is only supported for Incoming Call (VoIP) events.')
  })

  it('requires service for device-specific :device_id requests', () => {
    expect(
      validateEventForm({
        type: 'notification',
        deviceId: 'FCM_DEVICE_TOKEN',
        payload: { alert: { title: 'Hi' } },
      })
    ).toBe('Device-specific requests (/v3/notification/:device_id) require a top-level service.')

    expect(
      validateEventForm({
        type: 'notification',
        deviceId: 'FCM_DEVICE_TOKEN',
        payload: { service: 'fcm', alert: { title: 'Hi' } },
      })
    ).toBeNull()
  })
})
