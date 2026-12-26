import { useMemo, useState } from 'react'
import { Play, Plus, Trash2 } from 'lucide-react'
import { PLATFORMS, PRIORITIES, PROVIDERS } from '../../constants/api'
import { Alert } from '../../components/ui/Alert'
import { Button } from '../../components/ui/Button'
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '../../components/ui/Card'
import { Input, Label, Select } from '../../components/ui/Field'
import { HighlightedCode } from './JsonHighlight'
import { validateEventForm } from './validateEventForm'

const NOTIFICATION_TYPES = [
  { id: 'data', label: 'Silent Data' },
  { id: 'notification', label: 'Visible Notification' },
  { id: 'voip', label: 'Incoming Call (VoIP)' },
]

const EMPTY_RECIPIENT = { token: '', platform: 'android', provider: 'fcm' }

const PRESETS = {
  notification: {
    type: 'notification',
    title: 'Hello',
    body: 'You have a new message',
    callerName: '',
    callId: '',
    recipients: [{ token: 'FCM_TOKEN', platform: 'android', provider: 'fcm' }],
    dataRows: [{ key: 'conversation_id', value: '42' }],
    priority: 'high',
    ttl: '',
  },
  data: {
    type: 'data',
    title: '',
    body: '',
    callerName: '',
    callId: '',
    recipients: [{ token: 'FCM_TOKEN', platform: 'ios', provider: 'fcm' }],
    dataRows: [
      { key: 'action', value: 'sync' },
      { key: 'conversation_id', value: '42' },
    ],
    priority: 'high',
    ttl: '',
  },
  voip: {
    type: 'voip',
    title: 'Alice',
    body: 'Incoming call',
    callerName: 'Alice',
    callId: 'call-123',
    recipients: [
      { token: 'PUSHKIT_TOKEN', platform: 'ios', provider: 'apns_voip' },
      { token: 'FCM_TOKEN', platform: 'android', provider: 'fcm' },
    ],
    dataRows: [{ key: '', value: '' }],
    priority: 'high',
    ttl: '0',
  },
}

export function EventsBuilderForm({ executing, onExecute }) {
  const [type, setType] = useState('notification')
  const [eventId, setEventId] = useState('')
  const [priority, setPriority] = useState('high')
  const [ttl, setTtl] = useState('')
  const [collapseKey, setCollapseKey] = useState('')
  const [userIdsText, setUserIdsText] = useState('')
  const [excludeDeviceIdsText, setExcludeDeviceIdsText] = useState('')

  // Visible notification & VoIP notification fields
  const [title, setTitle] = useState('')
  const [body, setBody] = useState('')

  // VoIP-specific fields (mapped to data.caller_name and data.call_id per OpenAPI spec)
  const [callerName, setCallerName] = useState('')
  const [callId, setCallId] = useState('')

  // Device recipients
  const [recipients, setRecipients] = useState([{ ...EMPTY_RECIPIENT }])

  // Additional data key-value pairs
  const [dataRows, setDataRows] = useState([{ key: '', value: '' }])

  // Target route mode & request options
  const [service, setService] = useState('fcm')
  const [deviceId, setDeviceId] = useState('')
  const [badge, setBadge] = useState('')
  const [sound, setSound] = useState('')
  const [sync, setSync] = useState(true)
  const [validationError, setValidationError] = useState(null)

  function applyPreset(presetKey) {
    const p = PRESETS[presetKey]
    setType(p.type)
    setService(p.type === 'voip' ? '' : 'fcm')
    setDeviceId('')
    setTitle(p.title)
    setBody(p.body)
    setBadge('')
    setSound('')
    setCallerName(p.callerName)
    setCallId(p.callId)
    setRecipients(p.recipients.map((r) => ({ ...r })))
    setDataRows(p.dataRows.map((d) => ({ ...d })))
    setPriority(p.priority)
    setTtl(p.ttl)
    setValidationError(null)
  }

  function handleTypeChange(nextType) {
    setType(nextType)
    setValidationError(null)
    if (nextType !== 'voip') {
      if (service === 'apns_voip') setService('fcm')
      setRecipients((prev) =>
        prev.map((r) => (r.provider === 'apns_voip' ? { ...r, provider: 'fcm' } : r))
      )
    }
  }

  function addRecipient() {
    setRecipients((prev) => [...prev, { ...EMPTY_RECIPIENT }])
  }

  function updateRecipient(index, field, value) {
    setRecipients((prev) =>
      prev.map((row, idx) => (idx === index ? { ...row, [field]: value } : row))
    )
  }

  function removeRecipient(index) {
    setRecipients((prev) => (prev.length <= 1 ? prev : prev.filter((_, idx) => idx !== index)))
  }

  function addDataRow() {
    setDataRows((prev) => [...prev, { key: '', value: '' }])
  }

  function updateDataRow(index, field, value) {
    setDataRows((prev) =>
      prev.map((row, idx) => (idx === index ? { ...row, [field]: value } : row))
    )
  }

  function removeDataRow(index) {
    setDataRows((prev) => (prev.length <= 1 ? [{ key: '', value: '' }] : prev.filter((_, idx) => idx !== index)))
  }

  const trimmedDeviceId = deviceId.trim()
  const isDeviceSpecific = Boolean(trimmedDeviceId)

  const { payload, idError, ttlError } = useMemo(() => {
    const obj = {}
    if (service) obj.service = service
    if (type !== 'notification' || !isDeviceSpecific) obj.type = type

    let idErr = null
    if (eventId.trim()) {
      const trimmedId = eventId.trim()
      if (new TextEncoder().encode(trimmedId).length > 128) {
        idErr = 'Event ID (id) must be at most 128 bytes.'
      } else {
        obj.id = trimmedId
      }
    }

    if (!isDeviceSpecific) {
      const parsedUserIds = userIdsText
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean)
      if (parsedUserIds.length === 1) {
        obj.user_id = parsedUserIds[0]
      } else if (parsedUserIds.length > 1) {
        obj.user_ids = parsedUserIds
      }
    }

    // Build canonical alert object for notification and voip types
    if (type === 'notification' || type === 'voip') {
      const alert = {}
      if (title.trim()) alert.title = title.trim()
      if (body.trim()) alert.body = body.trim()
      if (sound.trim()) alert.sound = sound.trim()
      if (badge.trim() !== '') {
        const b = Number(badge)
        if (Number.isInteger(b) && b >= 0) alert.badge = b
      }
      if (Object.keys(alert).length > 0) obj.alert = alert
    }

    // Build data object preserving string values
    const dataObj = {}
    if (type === 'voip') {
      if (callId.trim()) dataObj.call_id = callId.trim()
      if (callerName.trim()) dataObj.caller_name = callerName.trim()
    }
    for (const row of dataRows) {
      const k = row.key.trim()
      if (k) {
        dataObj[k] = row.value
      }
    }
    if (Object.keys(dataObj).length > 0) {
      obj.data = dataObj
    }

    if (!isDeviceSpecific) {
      // Build tokens array
      const validTokens = recipients
        .filter((r) => r.token.trim())
        .map((r) => ({
          platform: r.platform,
          provider: r.provider,
          token: r.token.trim(),
        }))
      if (validTokens.length > 0) {
        obj.tokens = validTokens
      }
    }

    if (priority !== 'high') obj.priority = priority
    if (ttl.trim() !== '') {
      const t = Number(ttl)
      if (!Number.isInteger(t) || t < 0 || t > 2419200) {
        return { payload: obj, idError: idErr, ttlError: 'time_to_live must be an integer between 0 and 2419200 seconds.' }
      }
      obj.time_to_live = t
    }
    if (collapseKey.trim()) obj.collapse_key = collapseKey.trim()

    if (!isDeviceSpecific) {
      const excluded = excludeDeviceIdsText
        .split(',')
        .map((s) => s.trim())
        .filter(Boolean)
      if (excluded.length > 0) obj.exclude_device_ids = excluded
    }

    return { payload: obj, idError: idErr, ttlError: null }
  }, [service, isDeviceSpecific, type, eventId, userIdsText, title, body, badge, sound, callerName, callId, dataRows, recipients, priority, ttl, collapseKey, excludeDeviceIdsText])

  function validate() {
    return validateEventForm({ type, payload, deviceId: trimmedDeviceId, idError, ttlError })
  }

  async function handleSubmit(e) {
    e.preventDefault()
    const err = validate()
    setValidationError(err)
    if (err) return
    await onExecute({ payload, sync, deviceId: trimmedDeviceId })
  }

  return (
    <form onSubmit={handleSubmit} className="space-y-5">
      <Card>
        <CardHeader
          actions={
            <div className="flex flex-wrap items-center gap-1.5">
              <span className="text-xs text-slate-500">Presets:</span>
              <Button type="button" variant="secondary" size="sm" onClick={() => applyPreset('notification')}>
                Notification
              </Button>
              <Button type="button" variant="secondary" size="sm" onClick={() => applyPreset('data')}>
                Silent Data
              </Button>
              <Button type="button" variant="secondary" size="sm" onClick={() => applyPreset('voip')}>
                VoIP Call
              </Button>
            </div>
          }
        >
          <CardTitle>Notification Builder</CardTitle>
          <CardDescription>
            Select a notification type and fill in the fields. JSON is generated automatically.
          </CardDescription>
        </CardHeader>
        <CardContent className="space-y-5">
          {/* Type selector */}
          <div>
            <Label required>Notification Type</Label>
            <div className="grid grid-cols-1 gap-2 rounded-lg border border-slate-200 bg-slate-100 p-1 sm:grid-cols-3">
              {NOTIFICATION_TYPES.map((item) => {
                const active = type === item.id
                return (
                  <button
                    key={item.id}
                    type="button"
                    onClick={() => handleTypeChange(item.id)}
                    className={`cursor-pointer rounded-md px-3 py-2 text-xs font-medium transition-colors ${
                      active
                        ? 'bg-white text-slate-900 shadow-sm'
                        : 'text-slate-600 hover:text-slate-900'
                    }`}
                  >
                    {item.label}
                  </button>
                )
              })}
            </div>
          </div>

          {/* VoIP Call Fields */}
          {type === 'voip' ? (
            <div className="space-y-4 rounded-lg border border-slate-200 bg-slate-50/70 p-4">
              <div className="text-xs font-semibold text-slate-700">Incoming Call Details</div>
              <div className="grid gap-4 sm:grid-cols-2">
                <div>
                  <Label htmlFor="voip-caller">Caller Name</Label>
                  <Input
                    id="voip-caller"
                    placeholder="Alice"
                    value={callerName}
                    onChange={(e) => setCallerName(e.target.value)}
                  />
                </div>
                <div>
                  <Label htmlFor="voip-call-id">Call ID</Label>
                  <Input
                    id="voip-call-id"
                    placeholder="call-123"
                    value={callId}
                    onChange={(e) => setCallId(e.target.value)}
                  />
                </div>
              </div>
              <div className="grid gap-4 sm:grid-cols-2">
                <div>
                  <Label htmlFor="voip-title">Notification Title</Label>
                  <Input
                    id="voip-title"
                    placeholder="Alice"
                    value={title}
                    onChange={(e) => setTitle(e.target.value)}
                  />
                </div>
                <div>
                  <Label htmlFor="voip-body">Notification Body</Label>
                  <Input
                    id="voip-body"
                    placeholder="Incoming call"
                    value={body}
                    onChange={(e) => setBody(e.target.value)}
                  />
                </div>
              </div>
            </div>
          ) : null}

          {/* Visible Alert Fields */}
          {type === 'notification' ? (
            <div className="space-y-4 rounded-lg border border-slate-200 bg-slate-50/70 p-4">
              <div className="text-xs font-semibold text-slate-700">Alert Content (alert)</div>
              <div className="grid gap-4 sm:grid-cols-2">
                <div>
                  <Label htmlFor="notif-title" hint="Title or body required">Alert Title</Label>
                  <Input
                    id="notif-title"
                    placeholder="Hello"
                    value={title}
                    onChange={(e) => setTitle(e.target.value)}
                  />
                </div>
                <div>
                  <Label htmlFor="notif-body" hint="Title or body required">Alert Body</Label>
                  <Input
                    id="notif-body"
                    placeholder="You have a new message"
                    value={body}
                    onChange={(e) => setBody(e.target.value)}
                  />
                </div>
                <div>
                  <Label htmlFor="notif-badge" hint="Optional integer >= 0">Badge</Label>
                  <Input
                    id="notif-badge"
                    type="number"
                    min="0"
                    placeholder="1"
                    value={badge}
                    onChange={(e) => setBadge(e.target.value)}
                  />
                </div>
                <div>
                  <Label htmlFor="notif-sound" hint="Optional">Sound</Label>
                  <Input
                    id="notif-sound"
                    placeholder="default"
                    value={sound}
                    onChange={(e) => setSound(e.target.value)}
                  />
                </div>
              </div>
            </div>
          ) : null}

          {/* Delivery Options */}
          <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-3">
            <div>
              <Label htmlFor="ev-service">Service</Label>
              <Select id="ev-service" value={service} onChange={(e) => setService(e.target.value)}>
                <option value="">Per-target (mixed providers)</option>
                {PROVIDERS.map((p) => (
                  <option key={p} value={p} disabled={p === 'apns_voip' && type !== 'voip'}>
                    {p}
                  </option>
                ))}
              </Select>
            </div>
            <div>
              <Label htmlFor="ev-device-id" hint="Optional :device_id route">Device Token Path</Label>
              <Input
                id="ev-device-id"
                placeholder="Leave empty for /v3/notification"
                value={deviceId}
                onChange={(e) => setDeviceId(e.target.value)}
              />
            </div>
            <div>
              <Label htmlFor="ev-priority">Priority</Label>
              <Select id="ev-priority" value={priority} onChange={(e) => setPriority(e.target.value)}>
                {PRIORITIES.map((p) => (
                  <option key={p} value={p}>
                    {p}
                  </option>
                ))}
              </Select>
            </div>
            <div>
              <Label htmlFor="ev-ttl" hint="0..2419200s">Time to Live (time_to_live)</Label>
              <Input
                id="ev-ttl"
                type="number"
                min="0"
                max="2419200"
                placeholder={type === 'voip' ? '0 (voip default)' : 'Optional'}
                value={ttl}
                onChange={(e) => setTtl(e.target.value)}
              />
            </div>
            <div>
              <Label htmlFor="ev-id" hint="Max 128 bytes">Correlation ID</Label>
              <Input
                id="ev-id"
                placeholder="Auto-generated if empty"
                value={eventId}
                onChange={(e) => setEventId(e.target.value)}
              />
            </div>
            <div>
              <Label htmlFor="ev-collapse">Collapse Key</Label>
              <Input
                id="ev-collapse"
                placeholder="Optional"
                value={collapseKey}
                onChange={(e) => setCollapseKey(e.target.value)}
              />
            </div>
          </div>

          {/* User IDs & Exclusions */}
          <div className="space-y-3">
            <div className="rounded-lg border border-slate-200 bg-slate-50 px-3 py-2 text-xs text-slate-600">
              <p>User-based delivery requires device tokens to be registered first using <code className="font-mono">POST /v1/tokens</code>.</p>
              <p className="mt-1">To send directly to a device, provide its token in the event request. Prior registration is not required.</p>
            </div>
            <div className="grid gap-4 sm:grid-cols-2">
              <div>
                <Label htmlFor="ev-users" hint="Comma-separated">User IDs</Label>
                <Input
                  id="ev-users"
                  placeholder="alice, bob"
                  value={userIdsText}
                  onChange={(e) => setUserIdsText(e.target.value)}
                />
                <p className="mt-1 text-xs text-slate-500">
                  <code className="font-mono">user_id</code>: Send this notification to all registered devices belonging to one user. <code className="font-mono">user_ids</code>: Enter multiple user IDs to target multiple users. Their device tokens must already be registered.
                </p>
              </div>
              <div>
                <Label htmlFor="ev-exclude" hint="Comma-separated">Exclude Device IDs</Label>
                <Input
                  id="ev-exclude"
                  placeholder="device-1"
                  value={excludeDeviceIdsText}
                  onChange={(e) => setExcludeDeviceIdsText(e.target.value)}
                />
                <p className="mt-1 text-xs text-slate-500">
                  Optional device IDs to skip during token-store lookup.
                </p>
              </div>
            </div>
          </div>

          {/* Device Recipients */}
          <div className="space-y-3">
            <div className="flex items-center justify-between gap-4">
              <div>
                <Label>Device Recipients</Label>
                <p className="text-xs text-slate-500">
                  Add device tokens directly to send notifications without user-based lookup.
                </p>
              </div>
              <Button type="button" variant="secondary" size="sm" onClick={addRecipient}>
                <Plus className="h-3.5 w-3.5" />
                Add Recipient
              </Button>
            </div>
            <div className="space-y-2">
              {recipients.map((row, idx) => (
                <div
                  key={idx}
                  className="grid gap-2 rounded-lg border border-slate-200 bg-slate-50/70 p-3 sm:grid-cols-12"
                >
                  <div className="sm:col-span-5">
                    <Input
                      aria-label={`Device token ${idx + 1}`}
                      placeholder="Device token"
                      value={row.token}
                      onChange={(e) => updateRecipient(idx, 'token', e.target.value)}
                    />
                  </div>
                  <div className="sm:col-span-3">
                    <Select
                      aria-label={`Platform ${idx + 1}`}
                      value={row.platform}
                      onChange={(e) => updateRecipient(idx, 'platform', e.target.value)}
                    >
                      {PLATFORMS.map((pl) => (
                        <option key={pl} value={pl}>
                          {pl}
                        </option>
                      ))}
                    </Select>
                  </div>
                  <div className="sm:col-span-3">
                    <Select
                      aria-label={`Provider ${idx + 1}`}
                      value={row.provider}
                      onChange={(e) => updateRecipient(idx, 'provider', e.target.value)}
                    >
                      {PROVIDERS.map((p) => (
                        <option key={p} value={p} disabled={p === 'apns_voip' && type !== 'voip'}>
                          {p}
                        </option>
                      ))}
                    </Select>
                  </div>
                  <div className="flex items-center justify-end sm:col-span-1">
                    <Button
                      type="button"
                      variant="ghost"
                      size="sm"
                      onClick={() => removeRecipient(idx)}
                      disabled={recipients.length <= 1}
                      aria-label={`Remove recipient ${idx + 1}`}
                    >
                      <Trash2 className="h-4 w-4 text-slate-500" />
                    </Button>
                  </div>
                </div>
              ))}
            </div>
          </div>

          {/* Additional Data Key-Value Editor */}
          <div className="space-y-3">
            <div className="flex items-center justify-between">
              <Label hint="Optional string key-value pairs">Additional Data</Label>
              <Button type="button" variant="secondary" size="sm" onClick={addDataRow}>
                <Plus className="h-3.5 w-3.5" />
                Add Data Field
              </Button>
            </div>
            <div className="space-y-2">
              {dataRows.map((row, idx) => (
                <div key={idx} className="grid grid-cols-12 gap-2">
                  <div className="col-span-5">
                    <Input
                      aria-label={`Data key ${idx + 1}`}
                      placeholder="Key (e.g. action)"
                      value={row.key}
                      onChange={(e) => updateDataRow(idx, 'key', e.target.value)}
                    />
                  </div>
                  <div className="col-span-6">
                    <Input
                      aria-label={`Data value ${idx + 1}`}
                      placeholder="Value (e.g. sync)"
                      value={row.value}
                      onChange={(e) => updateDataRow(idx, 'value', e.target.value)}
                    />
                  </div>
                  <div className="col-span-1 flex items-center justify-end">
                    <Button
                      type="button"
                      variant="ghost"
                      size="sm"
                      onClick={() => removeDataRow(idx)}
                      aria-label={`Remove data field ${idx + 1}`}
                    >
                      <Trash2 className="h-4 w-4 text-slate-500" />
                    </Button>
                  </div>
                </div>
              ))}
            </div>
          </div>

          {/* Sync Option */}
          <label className="flex cursor-pointer items-center gap-2.5 rounded-lg border border-slate-200 bg-slate-50 px-3 py-2.5 text-xs text-slate-700">
            <input
              type="checkbox"
              checked={sync}
              onChange={(e) => setSync(e.target.checked)}
              className="h-4 w-4 rounded border-slate-300 text-slate-900"
            />
            <span>
              <strong>Synchronous delivery (?sync=true)</strong> — Synchronous mode returns per-device delivery results when supported.
            </span>
          </label>

          {validationError ? (
            <Alert variant="warning" title="Validation error">
              {validationError}
            </Alert>
          ) : null}

          <div className="flex justify-end">
            <Button type="submit" disabled={executing}>
              <Play className="h-4 w-4" />
              {executing
                ? 'Executing…'
                : `Execute POST ${deviceId.trim() ? `/v3/notification/${deviceId.trim()}` : '/v3/notification'}`}
            </Button>
          </div>
        </CardContent>
      </Card>

      {/* Read-only Generated JSON Preview */}
      <Card>
        <CardHeader>
          <CardTitle>Generated JSON Preview</CardTitle>
          <CardDescription>
            Read-only payload for{' '}
            <code className="font-mono">
              POST{' '}
              {deviceId.trim()
                ? `/v3/notification/${deviceId.trim()}`
                : `/v3/notification${sync ? '?sync=true' : ''}`}
            </code>
          </CardDescription>
        </CardHeader>
        <CardContent>
          <HighlightedCode value={payload} mode="json" maxHeight="max-h-72" />
        </CardContent>
      </Card>
    </form>
  )
}
