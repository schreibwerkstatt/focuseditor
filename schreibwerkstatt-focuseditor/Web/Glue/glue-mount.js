// Der initiale Aufruf von `initSpellcheckIfEnabled()` nach dem Mount.
//
// Fragment des EINEN Boot-Moduls: teilt sich dessen Scope, s. WebAssets.swift.

// ── Rechtschreibung initialer Mount ─────────────────────────────
// Die eigentliche Logik liegt in `initSpellcheckIfEnabled` (oben
// definiert + exposed), damit Swift sie nachträglich erneut
// anstossen kann (Offline-Boot-Lücke). Hier nur der erste,
// synchrone Boot-Versuch — schlägt er fehl (offline/serverseitig
// aus), mergt sich das beim nächsten Server-Kontakt automatisch.
await initSpellcheckIfEnabled();
