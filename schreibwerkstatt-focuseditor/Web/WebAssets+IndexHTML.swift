//
//  WebAssets+IndexHTML.swift
//  schreibwerkstatt-focuseditor
//
//  Der Boot-/Bridge-Glue der Mac-Schale (`indexHTML`) für das OTA-Editor-Bundle.
//
//  Das `index.html` ist NICHT Teil des Server-Bundles (Editor-SSoT) — es ist
//  Client-Glue (adaptiert die WKWebView-Bridge `window.__focusBridge` auf den
//  standalone-Vertrag und mountet die Focus-Engine). Der EditorBundleStore
//  schreibt es nach dem Entpacken in den Cache, mit den `<link>`-Tags aus den
//  `cssFiles` des Bundle-Manifests (Reihenfolge = Link-Reihenfolge).
//

import Foundation

extension WebAssets {
    /// Escaped einen String für die Verwendung in einem doppelt-gequoteten
    /// HTML-Attribut. Die CSS-Pfade stammen aus dem OTA-Bundle-Manifest
    /// (Trust-Grenze) — ein Pfad mit `"`/`<`/`>`/`&` würde sonst aus dem
    /// href-Attribut ausbrechen und Markup ins Boot-HTML injizieren, das mit
    /// Bridge-Zugriff im Page-World läuft.
    private static func htmlAttributeEscaped(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Swift-String als JS-Literal. `<` wird mit-escaped, damit kein Text den
    /// umgebenden `<script>`-Block schliessen kann.
    private static func jsString(_ s: String) -> String {
        let data = (try? JSONEncoder().encode(s)) ?? Data("\"\"".utf8)
        return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "<", with: "\\u003C")
    }

    /// Content-Security-Policy des Boot-Dokuments. HARTE REGEL „WebView lädt nur
    /// lokal": der Navigations-Guard (`FocusWebView.decidePolicyFor`) sieht nur
    /// Navigationen, nicht Unterressourcen — ein aus Safari eingefügtes
    /// `<img src="https://…">` oder eine externe CSS-`url()` lüde WebKit sonst
    /// selbst aus dem Netz (IP + Lesezeitpunkt an Dritte). Erlaubt ist nur das
    /// eigene Scheme plus `data:`/`blob:` für Bilder und Schriften (das
    /// Editor-CSS nutzt `data:`-SVGs). `'unsafe-inline'` braucht das Boot-Modul
    /// (Inline-`<script>`) und die Typografie-Override-Schicht (`<style>`).
    /// WKUserScripts und `callAsyncJavaScript` unterliegen der CSP nicht.
    /// Externe Bilder bleiben im HTML stehen (und synchen normal) — sie werden
    /// hier nur nicht geladen. `swk-app` = `AppScheme.scheme` (literal, weil das
    /// Test-Target `AppSchemeHandler.swift` nicht mitkompiliert).
    static let contentSecurityPolicy = [
        "default-src 'self' swk-app:",
        "script-src 'self' swk-app: 'unsafe-inline'",
        "style-src 'self' swk-app: 'unsafe-inline'",
        "img-src 'self' swk-app: data: blob:",
        "font-src 'self' swk-app: data:",
        "connect-src 'self' swk-app:",
        "media-src 'none'",
        "object-src 'none'",
        "frame-src 'none'",
        "form-action 'none'",
        "base-uri 'self'",
    ].joined(separator: "; ")

    static func indexHTML(cssFiles: [String], sourceCommit: String) -> String {
        let links = cssFiles
            .map { "  <link rel=\"stylesheet\" href=\"\(htmlAttributeEscaped($0))\">" }
            .joined(separator: "\n")
        return """
        <!doctype html>
        <html lang="\(L10nStore.shared.localeCode)">
        <head>
          <meta charset="utf-8">
          <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <title>Schreibwerkstatt — Focus-Editor</title>
          <!-- GENERIERT vom EditorBundleStore aus dem OTA-Bundle (Quelle @\(htmlAttributeEscaped(sourceCommit))). Nicht von Hand editieren. -->
          <script>
            // Theme-Brücke: Die Editor-CSS schaltet Dark Mode NUR über
            // :root[data-theme="dark"] (theme-init.js aus dem Hauptrepo läuft
            // hier nicht). Die native AppearanceController setzt NSApp.appearance,
            // die WKWebView erbt sie → prefers-color-scheme stimmt. Wir spiegeln
            // diese Media-Query auf data-theme (vor erstem Paint = FOUC-sicher)
            // und folgen Live-Umschaltungen (System wie auch manuell Hell/Dunkel).
            (function () {
              var mq = window.matchMedia('(prefers-color-scheme: dark)');
              var sync = function () {
                document.documentElement.setAttribute('data-theme', mq.matches ? 'dark' : 'light');
              };
              sync();
              mq.addEventListener ? mq.addEventListener('change', sync) : mq.addListener(sync);
            })();
          </script>
        \(links)
          <style>
        \(bootCSS)
          </style>
        </head>
        <body>
          <!-- Mount-Punkt für den Standalone-Focus-Editor. -->
          <div id="mount"></div>
          <div id="boot-status">\(htmlAttributeEscaped(t("editor.boot.loading")))</div>

          <!-- Ruhige Leerfläche (keine Seite offen). Per body.sw-no-page eingeblendet. -->
          <div id="sw-empty">
            <svg class="sw-empty__mark" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" stroke-linejoin="round">
              <path d="M6 3 H13 L19 9 V21 H6 Z"/>
              <path d="M13 3 V9 H19"/>
            </svg>
            <p class="sw-empty__title">\(htmlAttributeEscaped(t("editor.empty.title")))</p>
            <p class="sw-empty__hint">\(htmlAttributeEscaped(t("editor.empty.hint"))) <kbd>⌘O</kbd></p>
          </div>

          <script type="module">
            // Boot der nativen Schale: adaptiert die WKWebView-Bridge (window.__focusBridge:
            // load/save/list) auf den standalone-Bridge-Vertrag (loadPage/savePage) und
            // mountet die Focus-Engine. Die Bridge-Facade liegt at-document-start bereit
            // (WKUserScript). Im reinen Browser (ohne Swift) fehlt sie → Hinweis statt Crash.
            const status = document.getElementById('boot-status');
            const fb = window.__focusBridge;
            try {
              if (!fb) throw new Error('window.__focusBridge fehlt (kein nativer Kontext)');
              // Spellcheck-Nachzieh-Fn SEHR FRÜH der Facade unterlegen — noch
              // VOR dem ersten await (standalone-Import). Die
              // Funktionsdeklaration weiter unten ist im try-Block gehoisted,
              // darum ist `initSpellcheckIfEnabled` hier bereits im Scope. So
              // kann Swifts `pushDeferredSpellcheckInit` die Race gegen die
              // lange Modul-Importphase nicht verlieren — sobald das Boot-
              // Modul überhaupt läuft, hängt die FN an der Facade.
              window.__focusBridge._trySpellcheckInit = initSpellcheckIfEnabled;
              const { mountStandaloneFocus } = await import('./js/editor/focus/standalone.js');

              // Offene Seite + ihr Buch — die Rechtschreibprüfung reicht die
              // bookId an den Server, der daraus die Locale (de-CH) auflöst.
              let currentPageId = null;
              let currentBookId = null;
              // Hatte der Boot eine echte Seite zu laden? Wenn nein (leeres/
              // ungesynctes Buch), startet die App in der ruhigen Leerfläche
              // statt mit einer leeren Schreibfläche.
              let bootHadPage = false;
              // Ersatznamen, falls Swift keinen Seitennamen mitliefert.
              const UNTITLED = \(jsString(t("picker.untitled")));

        \(glueJS)
            } catch (e) {
              status.className = 'err';
              status.textContent = 'Boot-Fehler: ' + (e && e.message ? e.message : e);
              fb?.log?.('Boot-Fehler: ' + e, 'error');
              console.error(e);
            }
          </script>
        </body>
        </html>
        """
    }
}
