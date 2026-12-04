import { useEffect, useRef, useState } from 'react';
import { invoke } from '@tauri-apps/api/core';
import { listen } from '@tauri-apps/api/event';
import { FiChevronDown } from 'react-icons/fi';

type ClockSettings = { enabled: boolean; minimumMhz: number; maximumMhz: number };
const defaults: ClockSettings = { enabled: false, minimumMhz: 0, maximumMhz: 0 };

export default function OptiflowClockSettings() {
  const [saved, setSaved] = useState<ClockSettings>(defaults);
  const [minimum, setMinimum] = useState('');
  const [maximum, setMaximum] = useState('');
  const [enabled, setEnabled] = useState(false);
  const [busy, setBusy] = useState(true);
  // The panel starts closed, so open it when an error arrives.
  const panelRef = useRef<HTMLDetailsElement>(null);
  const showError = (error: string) => {
    setMessage(error);
    if (panelRef.current) panelRef.current.open = true;
  };
  const [message, setMessage] = useState('');
  useEffect(() => {
    let cancelled = false;
    void invoke<ClockSettings>('get_optiflow_clock_settings').then(value => {
      if (cancelled) return;
      setSaved(value); setEnabled(value.enabled);
      setMinimum(value.minimumMhz ? String(value.minimumMhz) : '');
      setMaximum(value.maximumMhz ? String(value.maximumMhz) : '');
    }).catch(error => { if (!cancelled) showError(String(error)); })
      .finally(() => { if (!cancelled) setBusy(false); });
    const subscription = listen<string>('optiflow-clock-error', event => {
      if (!cancelled) showError(event.payload);
    });
    return () => { cancelled = true; void subscription.then(unlisten => unlisten()).catch(() => {}); };
  }, []);
  const min = Number(minimum), max = Number(maximum);
  const valid = !enabled || (minimum !== '' && maximum !== '' && Number.isInteger(min)
    && Number.isInteger(max) && min >= 300 && max >= min && max <= 5000);
  const save = async () => {
    setBusy(true); setMessage('');
    const value = { enabled, minimumMhz: enabled ? min : saved.minimumMhz,
      maximumMhz: enabled ? max : saved.maximumMhz };
    try {
      await invoke('save_optiflow_clock_settings', { settings: value });
      setSaved(value);
      setMessage(enabled
        ? 'Saved. Windows asks for administrator approval when the next playback starts. Clocks are not locked until then.'
        : 'Turned off. A running helper restores automatic clocks at its next check.');
    } catch (error) { setMessage(String(error)); }
    finally { setBusy(false); }
  };
  return <details ref={panelRef} className="settings-advanced optiflow-clock-settings">
    <summary>
      <span>
        Advanced GPU clock control (experimental)
        <small>{saved.enabled ? `${saved.minimumMhz}–${saved.maximumMhz} MHz during OptiFlow playback` : 'Off · needs administrator approval'}</small>
      </span>
      <FiChevronDown />
    </summary>
    <div className="settings-advanced-grid">
      <p className="settings-hint optiflow-clock-warning">
        These limits affect the whole NVIDIA GPU, including other apps, and can raise power use, heat, and fan
        noise. For PCs with one NVIDIA GPU only. Memory clocks, voltage, and power limits are not changed.
      </p>
      <div className="settings-toggle">
        <div className="settings-toggle-info">
          <label>Lock GPU clocks during OptiFlow playback</label>
          <span className="settings-toggle-desc">Active only while video plays with OptiFlow on. Off by default.</span>
        </div>
        <button type="button" className={`toggle-btn ${enabled ? 'active' : ''}`}
          aria-label="Enable advanced OptiFlow GPU clock control" aria-pressed={enabled}
          disabled={busy} onClick={() => setEnabled(!enabled)}><span className="toggle-slider" /></button>
      </div>
      <div className="settings-field">
        <label htmlFor="optiflow-clock-min">Minimum graphics clock (MHz)</label>
        <input id="optiflow-clock-min" type="number" min={300} max={5000} step={1}
          disabled={busy || !enabled} value={minimum} onChange={event => setMinimum(event.target.value)} />
      </div>
      <div className="settings-field">
        <label htmlFor="optiflow-clock-max">Maximum graphics clock (MHz)</label>
        <input id="optiflow-clock-max" type="number" min={300} max={5000} step={1}
          disabled={busy || !enabled} value={maximum} onChange={event => setMaximum(event.target.value)} />
        <span className="settings-hint">Cannot go above the limit your GPU driver reports.</span>
      </div>
      <p className="settings-hint">
        Pausing, stopping, turning this off, or closing Streamee restores automatic clocks, not
        previous custom locks. Do not use another clock-tuning tool at the same time. Range changes
        apply from the next playback. If the driver fails or the helper is forced to close, you may
        need to reset clocks by hand or restart the PC.
      </p>
      {!valid && <p className="settings-test-error" role="alert">Enter whole numbers from 300 to 5000 MHz. The minimum cannot be higher than the maximum.</p>}
      <div className="settings-actions">
        {message && <span role="status" className="settings-sync-message">{message}</span>}
        <button type="button" className="settings-btn settings-btn-test" disabled={busy || !valid} onClick={() => void save()}>
          {busy ? 'Please wait…' : 'Save clock settings'}
        </button>
      </div>
    </div>
  </details>;
}
