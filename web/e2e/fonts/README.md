# Offline Google Fonts for the e2e specs

The kiosk specs and the staff phone-layout checks serve the app's two Google Fonts
families from these files (`helpers/google-fonts.ts`), so a run makes no internet calls
and measures the same text on every machine. `fonts.css` is Google's stylesheet for
`family=Plus+Jakarta+Sans:wght@500;600;700;800&family=Source+Sans+3:wght@400;500;600;700`
(Chrome user agent), cut to the latin and latin-ext subsets; the `.woff2` files are the
four it names, with Google's file names.

To refresh them, fetch that stylesheet again, keep the `latin` and `latin-ext` blocks,
and download the files they name. The landing map's allow-lists depend on these metrics,
so rerun the kiosk projects after any change.

Both families are under the SIL Open Font License 1.1 (https://openfontlicense.org):

- Plus Jakarta Sans: Copyright 2020 The Plus Jakarta Sans Project Authors (https://github.com/tokotype/PlusJakartaSans).
- Source Sans 3: Copyright 2010-2020 Adobe (http://www.adobe.com/), with Reserved Font Name 'Source'.
