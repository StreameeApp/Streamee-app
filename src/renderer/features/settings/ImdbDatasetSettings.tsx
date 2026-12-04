import { useEffect, useState, useSyncExternalStore } from 'react';
import { FiDownload, FiRefreshCw, FiTrash2 } from 'react-icons/fi';
import {
  clearImdbDataset, getImdbDatasetSnapshot, initializeImdbDataset, refreshImdbDataset,
  setImdbDatasetEnabled, subscribeImdbDataset,
} from '../../services/imdb-dataset';
import './ImdbDatasetSettings.css';

interface Props {
  onOpenExternal: (url: string) => void;
}

export default function ImdbDatasetSettings({ onOpenExternal }: Props) {
  const dataset = useSyncExternalStore(subscribeImdbDataset, getImdbDatasetSnapshot);
  const [saving, setSaving] = useState(false);
  const [checking, setChecking] = useState(false);
  const [error, setError] = useState<string | null>(null);
  useEffect(() => { void initializeImdbDataset(); }, []);

  const toggle = async () => {
    setSaving(true);
    setError(null);
    try { await setImdbDatasetEnabled(!dataset.enabled); }
    catch (reason) { setError(String(reason)); }
    finally { setSaving(false); }
  };
  const refresh = async () => {
    setChecking(true);
    setError(null);
    try { await refreshImdbDataset(); }
    catch (reason) { setError(String(reason)); }
    finally { setChecking(false); }
  };
  const clear = async () => {
    setSaving(true);
    setError(null);
    try { await clearImdbDataset(); }
    catch (reason) { setError(String(reason)); }
    finally { setSaving(false); }
  };

  const formatDate = (value: string | number) => new Date(value).toLocaleString();

  return (
    <div className="settings-api-block imdb-dataset-settings">
      <div className="settings-api-copy">
        <h3>IMDb ratings</h3>
        <p>
          Saves IMDb scores and vote counts on this PC, so ratings work offline without an API key.
          Streamee checks for a new copy once a day while it runs. Local scores are used before OMDb.
          The Discover IMDb Score filter needs this local copy. The TMDB Score filter does not.
        </p>
        <p>
          For personal, non-commercial use under{' '}
          <button type="button" className="settings-inline-link" onClick={() => onOpenExternal('https://help.imdb.com/article/imdb/general-information/can-i-use-imdb-data-in-my-software/G5JTRESSHJBBHTGX')}>
            IMDb’s dataset terms
          </button>. The first download is about 9 MB, plus space for the local index.
        </p>
      </div>

      <div className="settings-field imdb-dataset-controls">
        <div className="settings-toggle">
          <div className="settings-toggle-info">
            <label>Download IMDb ratings</label>
            <span className="settings-toggle-desc">Takes effect at once. Turning it off keeps the saved copy on disk.</span>
          </div>
          <button
            type="button"
            className={`toggle-btn ${dataset.enabled ? 'active' : ''}`}
            role="switch"
            aria-checked={dataset.enabled}
            aria-label="Download IMDb ratings"
            disabled={saving || !dataset.available}
            onClick={() => { void toggle(); }}
          >
            <span className="toggle-slider" />
          </button>
        </div>

        <div className="imdb-dataset-status" role="status" aria-live="polite">
          {!dataset.initialized ? 'Loading dataset settings…'
            : !dataset.available ? dataset.error || 'Available in the Streamee desktop app.'
            : !dataset.enabled ? dataset.refreshing ? 'Stopping the current IMDb update…'
              : dataset.ready ? 'Off. The saved copy is kept but not used.' : 'Off. Turn on to download a personal copy.'
            : dataset.refreshing ? dataset.ready ? 'Updating IMDb ratings… Saved scores stay available.' : 'Downloading IMDb ratings…'
            : dataset.ready ? `${dataset.entryCount.toLocaleString()} title ratings saved on this PC.`
            : 'Waiting for the first download.'}
        </div>

        {(dataset.downloadedAt !== null || dataset.lastCheckedAt !== null || dataset.sourceModifiedAt) && (
          <dl className="imdb-dataset-meta">
            {dataset.downloadedAt !== null && (
              <div><dt>Downloaded</dt><dd>{formatDate(dataset.downloadedAt)}</dd></div>
            )}
            {dataset.lastCheckedAt !== null && (
              <div><dt>Last checked</dt><dd>{formatDate(dataset.lastCheckedAt)}</dd></div>
            )}
            {dataset.sourceModifiedAt && (
              <div><dt>IMDb file updated</dt><dd>{formatDate(dataset.sourceModifiedAt)}</dd></div>
            )}
          </dl>
        )}

        {(error || dataset.available && dataset.error) && (
          <span className="settings-test-error" role="alert">{error || dataset.error}</span>
        )}

        <div className="imdb-dataset-actions">
          {!dataset.available && dataset.initialized && dataset.error ? (
            <button type="button" className="settings-btn settings-btn-test"
              onClick={() => { void initializeImdbDataset(true); }}>
              <FiRefreshCw /> Retry connection
            </button>
          ) : (
            <button
              type="button"
              className="settings-btn settings-btn-test"
              disabled={!dataset.available || !dataset.enabled || dataset.refreshing || saving || checking}
              onClick={() => { void refresh(); }}
            >
              {dataset.ready ? <FiRefreshCw /> : <FiDownload />}
              {dataset.refreshing || checking ? 'Updating…' : dataset.ready ? 'Check for update' : 'Download now'}
            </button>
          )}
          {(dataset.ready || dataset.refreshing) && (
            <button type="button" className="settings-btn settings-btn-danger" disabled={!dataset.available || saving}
              onClick={() => { void clear(); }}>
              <FiTrash2 /> Delete saved ratings
            </button>
          )}
        </div>
        {(dataset.ready || dataset.refreshing) && (
          <span className="settings-hint">Deleting the saved ratings also turns downloads off.</span>
        )}

        <span className="settings-hint">
          Information courtesy of{' '}
          <button type="button" className="settings-inline-link" onClick={() => onOpenExternal('https://www.imdb.com/')}>
            IMDb (https://www.imdb.com)
          </button>. Used with permission.
        </span>
      </div>
    </div>
  );
}
