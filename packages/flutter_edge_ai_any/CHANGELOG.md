## 0.2.0
- Breaking: any-sync-sdk 0.8.3, deletable manifests, merged forks; 0.1 locations refused, 0.1 cannot reopen upgraded data.
- `AnySyncAccount.deleteLocation` deletes the documents this device has, then the location.
- Editor bodies are off by default: `AnySyncAccount.open(writeDisplayBody: true)` turns them on.

## 0.1.0
- First release, experimental: a RAG vector-store provider over any-sync spaces, native only (#851).
