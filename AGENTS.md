# sync_engine

End-to-end encrypted sync for Flutter, with CloudKit as the remote store via `cloud_kit_database`.

## Commands

```bash
flutter pub get
flutter analyze --no-pub
flutter test
```

## Boundary

- The engine does not resolve conflicts. The app does.
- Writes go through one serialized chain. `init(writeAuthenticated:)` chooses the write format.
- Master keys stay in `KeyManager`. Do not log key material.
- Depend on the git tag. Do not point docs or imports at a monorepo path.
