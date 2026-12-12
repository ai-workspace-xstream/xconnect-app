# Vault contract for Android upload signing

Store the Android upload key in the existing Vault KV v2 mount at
`kv/data/github-actions/xconnect-android-play-signing`. The GitHub Actions role
`github-actions-xconnect-app` reads this path through JWT/OIDC and should have
read access to this path only.

| Vault field | Temporary build value | Meaning |
| --- | --- | --- |
| `ANDROID_KEYSTORE_BASE64` | `android/upload-keystore.jks` | Base64 encoded keystore bytes |
| `ANDROID_KEYSTORE_PASSWORD` | `storePassword` | Keystore password |
| `ANDROID_KEY_ALIAS` | `keyAlias` | Upload key alias |
| `ANDROID_KEY_PASSWORD` | `keyPassword` | Upload key password |

`storeFile` is intentionally not stored in Vault. CI writes the runner-local
absolute path into a temporary `android/key.properties`, builds the APK/AAB,
and removes generated files on exit. The local `android/key.properties` file,
`.jks`, and `.keystore` files are ignored by Git and must never be committed.

After creating the upload keystore on a trusted workstation, populate Vault
without placing passwords in the repository:

```bash
export ANDROID_KEYSTORE_PASSWORD='...'
export ANDROID_KEY_ALIAS='xconnect-upload'
export ANDROID_KEY_PASSWORD='...'
ANDROID_KEYSTORE_BASE64="$(base64 < /secure/path/xconnect-upload.jks | tr -d '\n')"
vault kv put -mount=kv github-actions/xconnect-android-play-signing \
  ANDROID_KEYSTORE_BASE64="$ANDROID_KEYSTORE_BASE64" \
  ANDROID_KEYSTORE_PASSWORD="$ANDROID_KEYSTORE_PASSWORD" \
  ANDROID_KEY_ALIAS="$ANDROID_KEY_ALIAS" \
  ANDROID_KEY_PASSWORD="$ANDROID_KEY_PASSWORD"
unset ANDROID_KEYSTORE_BASE64 ANDROID_KEYSTORE_PASSWORD ANDROID_KEY_ALIAS ANDROID_KEY_PASSWORD
```

Use `make build-android-play` for a release build. Pull requests do not read
this path; release branches, tags, and manual release runs use the Vault-backed
values. Rotate the upload key only with Google Play's upload-key reset process,
then update all four fields together and validate with an internal-test upload.

## KV paths and verification

The Vault KV v2 mount is `kv/`. The CLI logical path for the CI upload
credential is `kv/github-actions/xconnect-android-play-signing`. Vault's API
and the GitHub Actions OIDC policy use the corresponding data path
`kv/data/github-actions/xconnect-android-play-signing`.

The following paths were inspected on 2026-12-12:

| Logical path | Purpose or observed state |
| --- | --- |
| `kv/github-actions/xconnect-android-play-signing` | Android CI signing fields listed above. Versions 1 and 2 exist. |
| `kv/prod/services/xconnect/android/play` | Listed in KV metadata, with no current secret version at inspection. |
| `kv/CICD/shared/xconnect` | Shared CI/CD XConnect entry. It is not confirmed as an Android signing source. |

A Vault entry being present does not establish that its certificate is accepted
by Play. The version 2 signing certificate inspected on 2026-12-12 did not match
the upload certificate requested by Google Play. Version 1 could not be opened
with its stored keystore password. Confirm the fingerprint against Play Console
before uploading. Do not print or commit the keystore, passwords, token or
private signing material. Use an appropriately scoped Vault identity.

For read-only discovery and metadata, without displaying secret values:

```sh
vault kv list kv/github-actions/
vault kv metadata get kv/github-actions/xconnect-android-play-signing
vault kv metadata get kv/prod/services/xconnect/android/play
```

`~/.vault-token` is the Vault CLI's local authentication token, not the Android
upload key. Never include its contents in a document or command output.
