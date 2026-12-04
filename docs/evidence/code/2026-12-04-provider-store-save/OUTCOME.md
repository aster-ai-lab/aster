# Provider store save diagnostics

The Studio `main` pin `7bc08a8bc` includes GitHub-verified commit `5dbb3537f`. It adds English and Simplified Chinese descriptions for the existing provider configuration error and recovery paths. The provider bridge regression checks the actual `provider_store_unavailable` response in both languages. [Studio PR 17](https://github.com/aster-ai-lab/studio/pull/17)

In a disposable macOS ARM64 Studio profile, forcing the native configuration save to fail reproduced the untranslated error. The repaired renderer explained how to check configuration-directory permissions. The failed submission kept the original store digest and created no provider. After removing the fixture fault, retrying from the same form created exactly one provider and preserved both given endpoints. [Issue #326](https://github.com/aster-ai-lab/aster/issues/326) · [Native before and after receipt](native.json)

At the clean merged pin, the locale check verified 25,296 translations and 55 focused provider renderer tests passed. The parent pointer advance passed `just studio-land-check` in the existing checkout.

```sh
just studio-land-check
cd apps/studio
pnpm i18n:check
./node_modules/.bin/vitest run --project renderer src/renderer/data/__tests__/studioLocalProviderPlane.test.ts src/renderer/pages/settings/ProviderSettings/utils/__tests__/providerStoreRepair.test.ts src/renderer/pages/settings/ProviderSettings/ProviderList/__tests__/ProviderEditorDrawer.test.tsx
```

## Explicitly not claimed

The native save probe used a loopback provider and an isolated profile. Public Desktop acceptance and the historical external provider remain unverified.
