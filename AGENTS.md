# MailIsle / 信屿

- `MailisleClient/` is the Flutter multi-platform client. `MailisleServer/` is the Kotlin / Spring Boot API. `MailisleWeb/` is the Nuxt 3 SSR web frontend.
- Business configuration lives in properties files; use ignored `MailisleServer/config/application-local.properties` for local overrides. Never copy sibling projects' credentials, database contents, signing files, or production configuration.
- MailisleServer is an authenticated application gateway, not an SMTP/MX mail server. Provider transports implement `MailGateway`; keep mailbox hosting and future provisioning separate from application identity.
- Never return mailbox credentials or include them in logs. Preserve the encryption key together with database backups.
- Treat SMTP delivery as non-idempotent: an ambiguous result must not trigger automatic resending.
- Keep native and web UI code shared. Put credential storage, platform URLs, and other OS differences behind adapters.
- Validate server changes with `./gradlew test`; validate client changes with `flutter analyze` and `flutter test`; validate web changes with `npm run build` and `npm test`. Protocol integration tests use isolated local mail servers, never real personal accounts.
- Keep changes inside Mail unless the user explicitly asks to modify another project.
