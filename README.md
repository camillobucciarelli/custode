# password_manager

Flutter password manager with Android/iOS autofill integration and desktop browser autofill MVP.

## Autofill docs

- `docs/autofill_next_steps.md`
- `docs/desktop_browser_autofill.md`
- `desktop/safari/README.md`

## Sync docs

- `docs/google_drive_sync.md`

## Development

- Contributor setup, repository topology, and architecture: [CONTRIBUTING.md](CONTRIBUTING.md)
- Build, test, workflow, and agent guidelines: [AGENTS.md](AGENTS.md)
- Product specifications and implementation order: [specs/README.md](specs/README.md)

## License

Copyright (C) 2026 Camillo Bucciarelli

This program is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option) any
later version (`AGPL-3.0-or-later`). See [LICENSE](LICENSE).

Additional permissions under AGPL-3.0 section 7 — covering distribution through
application stores whose terms of service would otherwise be incompatible with
the AGPL — are granted in [LICENSE-EXCEPTIONS.txt](LICENSE-EXCEPTIONS.txt).

The desktop browser extension (`desktop/browser_extension/`) and the native
messaging host (`tool/native_host.dart`) are distributed separately under the
same terms; each distributed artifact ships its own copy of `LICENSE`.

Contributions are accepted only under the terms of [CONTRIBUTING.md](CONTRIBUTING.md)
and require signing the [CLA](CLA.md).

## Security and privacy

- Vulnerability reporting and security model: [SECURITY.md](SECURITY.md)
- Privacy policy: [PRIVACY.md](PRIVACY.md)

This project has never received an independent security audit.
