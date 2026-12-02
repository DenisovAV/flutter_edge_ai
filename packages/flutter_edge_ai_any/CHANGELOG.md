## 0.2.0
- Breaking: any-sync-sdk 0.8.3 and v2 bundles; 0.1 locations are refused, 0.1 cannot reopen upgraded data.
- Location manifests and both bundles are deletable objects; forks from concurrent installs are merged.
- `AnySyncAccount.deleteLocation` deletes a location for every device.
- Editor bodies are off by default: `AnySyncAccount.open(writeDisplayBody: true)` turns them on.

## 0.1.0
- First release, experimental: a RAG vector-store provider over any-sync spaces, native only (#851).
