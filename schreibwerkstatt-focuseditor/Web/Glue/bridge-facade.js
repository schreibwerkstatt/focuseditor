// Die Bridge-Facade: wird at-document-start in JEDE geladene Seite injiziert (auch
// ins OTA-Editor-Bundle) und stellt `window.__focusBridge` bereit: das einzige
// Primitiv, über das die WebView den Swift-Kern erreicht. `call(op, params)`
// liefert ein Promise mit der Swift-Antwort; `console.*` geht zusätzlich an den
// Swift-Logger. Bewusst schlank, keine Editor-Logik; die Boot-Fragmente (glue-*.js)
// adaptieren sie auf den standalone-Vertrag.
// Der Handler-Name `swBridge` muss `WebAssets.handlerName` entsprechen (Test).

(function () {
  'use strict';
  const handler = window.webkit
    && window.webkit.messageHandlers
    && window.webkit.messageHandlers.swBridge;

  if (!handler) {
    console.warn('[focus-bridge] Swift-Handler nicht verfügbar — kein nativer Kontext?');
    return;
  }

  // Einziges Brücken-Primitiv: liefert ein Promise mit dem Swift-Reply.
  const call = (op, params) => handler.postMessage({ op: op, params: params || {} });

  window.__focusBridge = {
    call,
    load: (pageId) => call('load', { pageId }),
    save: (pageId, html, baseUpdatedAt) => call('save', { pageId, html, baseUpdatedAt }),
    // Der letzte Save eines Abschnitts scheiterte beim Verlassen
    // (`handle.onSaveFailed`): Swift legt den Text neben der Datenbank ab.
    saveFailed: (pageId, name, html) =>
      call('saveFailed', { pageId: String(pageId), name: name == null ? null : String(name), html }),
    list: (bookId) => call('list', bookId == null ? {} : { bookId }),
    log:  (message, level) => call('log', { message: String(message), level: level || 'info' }),

    // Zuletzt geöffnete Seite (gerätelokal, pro Buch) — Boot-Restore.
    // loadPage bevorzugt sie für das aktive Buch, fällt sonst auf die erste
    // Seite des Buchs zurück. Ohne bookId: globaler (legacy) Wert.
    lastOpenPage: (bookId) => call('lastOpenPage', bookId == null ? {} : { bookId }),

    // In der Toolbar gewähltes Buch (gerätelokal, pro Server). loadPage
    // skopiert die initiale Seitenauswahl darauf, damit beim Start nie eine
    // Seite aus einem anderen Buch geladen wird. { bookId } | { bookId: null }.
    activeBook: () => call('activeBook', {}),

    // Editor meldet offene Seite + Dirty-Flag an Swift (Open-Page-Reload/-Schutz).
    // bookId hängt mit, damit Swift die zuletzt geöffnete Seite PRO Buch merkt
    // (Boot-Restore ohne Buch-Verwechslung).
    reportState: (pageId, dirty, bookId) =>
      call('editorState', { pageId: pageId == null ? null : String(pageId),
                            dirty: !!dirty,
                            bookId: bookId == null ? null : Number(bookId) }),

    // Rechtschreibprüfung (LanguageTool) — Proxy über den Swift-Kern. Die
    // WebView macht NIE direkten fetch; Settings (enabled/url/picky/rules)
    // liegen serverseitig und werden vom Proxy angewandt.
    spellcheckConfig: () => call('spellcheckConfig', {}),
    languagetoolCheck: (params) => call('languagetoolCheck', params || {}),
    dictionaryAdd: (params) => call('dictionaryAdd', params || {}),

    // Synonyme (Cmd+Shift+S) — wie die Rechtschreibung über den Swift-Kern,
    // NIE direkter fetch. synonymsThesaurus: OpenThesaurus (synchron, de-only);
    // synonymsAi: KI-Job — der Swift-Kern pollt die Job-Queue fertig und
    // liefert EIN Ergebnis zurück (der Editor muss nicht selbst pollen).
    synonymConfig: () => call('synonymConfig', {}),
    synonymsThesaurus: (params) => call('synonymsThesaurus', params || {}),
    synonymsAi: (params) => call('synonymsAi', params || {}),

    // Lokale Fokus-Granularität (paragraph/sentence/window-3/typewriter-only).
    // Boot-Pull; Live-Umschalten kommt zusätzlich als 'focusGranularity'-Event.
    focusGranularity: () => call('focusGranularity', {}),

    // Lokale Editor-Typografie (Schriftgrösse/Zeilenhöhe/measure/Familie/
    // Papier-Ton) als CSS-fertiges Payload. Boot-Pull; Live-Umschalten kommt
    // zusätzlich als 'editorTypography'-Event.
    editorTypography: () => call('editorTypography', {}),

    // Editor-Verhalten (Auto-Save-Debounce) — Boot-Pull, wird an
    // mountStandaloneFocus({ autosaveMs }) durchgereicht.
    editorBehavior: () => call('editorBehavior', {}),

    // Ein `openPage` wurde abgelehnt, die bisherige Seite bleibt offen.
    // reason: 'save' (lokales Sichern schlug fehl) | 'unavailable' (kein
    // Inhalt: nie geladen + offline, oder am Server gelöscht).
    openRefused: (pageId, reason) =>
      call('openRefused', { pageId: String(pageId), reason: String(reason) }),

    // Undo-Stack der WebView leeren. Der Editor rendert einen Seitenwechsel
    // per innerHTML — WebKits Undo-Einträge der VORIGEN Seite bleiben dabei
    // im Stack stehen und würden dort still verpuffen (Menü zeigt
    // „Widerrufen" aktiv, der Klick tut nichts). Nach jedem setPage einmal
    // aufrufen; dann gilt Undo immer nur für die offene Seite.
    resetUndo: () => call('resetUndo', {}),

    // Ein Widerrufen/Wiederherstellen hat gerade Text entfernt bzw. wieder
    // eingesetzt (`input`-Event mit inputType historyUndo/historyRedo).
    // WebKit fasst eine ganze Tippstrecke in EINEN Undo-Schritt zusammen
    // (gemessen: alles seit dem letzten Mausklick) — ein versehentliches ⌘Z
    // kann also viel Text auf einmal entfernen. Swift zeigt darum einen
    // Hinweis mit dem Rückweg (⌘⇧Z), statt es still passieren zu lassen.
    reportHistoryEdit: (kind, chars) =>
      call('historyEdit', { kind: String(kind), chars: Number(chars) || 0 }),

    // Lebende Schreibstatistik (Wörter/Zeichen) der offenen Seite an Swift
    // melden (Live-Stats + Schreibziel + Tages-Delta). Die pageId hängt mit,
    // damit Swift den „heute geschrieben"-Delta korrekt PRO Seite führt
    // (Tagesbaseline pro Seite). Feuert debounced bei Eingabe.
    reportStats: (words, chars, pageId, typed) =>
      call('reportStats', { words, chars, pageId: pageId == null ? null : String(pageId),
                            typed: typed !== false }),

    // Swift→JS Event-Bus. Der Editor-Host abonniert z. B. 'serverUpdate'
    // (saubere offene Seite wurde serverseitig aktualisiert → still neu laden).
    //
    // Seiten-Events (`openPage`/`closePage`) vor dem Mount: die Abos
    // entstehen erst nach `mountStandaloneFocus` + Boot-`loadPage` (beim
    // leeren Spiegel ggf. sekundenlang übers Netz). Bis dahin merkt sich
    // der Bus das JÜNGSTE Seiten-Event und spielt es bei `_markReady()`
    // ab — sonst wählte der Picker eine Seite, der Editor mountete aber
    // die Boot-Seite, und Toolbar + Schreibfläche zeigten Verschiedenes.
    // Andere Events (Typografie, Fokus …) puffern bewusst NICHT: deren
    // Wert holt der Boot-Pull ohnehin frisch, ein später Replay drehte
    // ihn auf einen älteren Stand zurück.
    _handlers: {},
    _ready: false,
    _pendingPageEvent: null,
    on: function (event, cb) {
      (this._handlers[event] = this._handlers[event] || []).push(cb);
    },
    _receive: function (event, payload) {
      if (!this._ready && (event === 'openPage' || event === 'closePage')) {
        this._pendingPageEvent = { event: event, payload: payload };
        return;
      }
      (this._handlers[event] || []).forEach(function (cb) {
        try { cb(payload); } catch (e) { console.error('[focus-bridge] handler', e); }
      });
    },
    _markReady: function () {
      if (this._ready) return;
      this._ready = true;
      const pending = this._pendingPageEvent;
      this._pendingPageEvent = null;
      if (pending) this._receive(pending.event, pending.payload);
    },

    // Verzögerter Spellcheck-Nachzieh-Versuch (Boot war offline ⇒
    // LanguageTool nie mounted). Swift ruft diese Funktion über
    // `pushDeferredSpellcheckInit` auf, sobald der Server in der
    // Sitzung erreicht wurde. Platzhalter `null` — das Boot-Modul
    // weist die echte Funktion SEHR früh zu (vor jeglichem await),
    // damit der Aufruf ab dem ersten Boot-Zyklus klappt.
    _trySpellcheckInit: null,

    // Block-IDs (`data-bid`) der drei Fassungen VOR dem Merge eindeutig machen und
    // aufeinander abstimmen. WebKit klont beim Enter den Absatz samt ID, der Merge
    // hält pro ID aber genau einen Block — ohne das hier verlor er die übrigen
    // Absätze still und ohne Konflikt. Am Server heissen sie anders: er vergibt
    // beim Save ab dem zweiten Vorkommen neue IDs, die der Client nie erfährt.
    // Gleiche Aufgabe wie shared/block-ids.js im Hauptrepo (nicht im OTA-Bundle).
    // Liefert HTML-Strings; gesetzt werden nur Attribute der obersten Ebene
    // (verschachtelte IDs sieht der Merge nicht).
    _alignBlockIds: function (baseHtml, localHtml, serverHtml) {
      const BLOCKS = 'P,H1,H2,H3,H4,H5,H6,UL,OL,BLOCKQUOTE,PRE,HR,FIGURE,TABLE,DIV'.split(',');
      const newBid = function () {
        return Array.from(crypto.getRandomValues(new Uint8Array(8)),
                          function (b) { return b.toString(16).padStart(2, '0'); }).join('');
      };
      const parse = function (html) {
        const root = document.createElement('template');
        root.innerHTML = html || '';
        const blocks = Array.from(root.content.children)
          .filter(function (el) { return el.hasAttribute('data-bid') || BLOCKS.includes(el.tagName); })
          .map(function (el) {
            return { el: el, bid: el.getAttribute('data-bid') || null,
                     sig: el.tagName + '|' + (el.textContent || '').replace(/\s+/g, ' ').trim() };
          });
        return { root: root, blocks: blocks };
      };
      // `keepByText`: von mehreren gleichen IDs behält sie der Block, dessen Text
      // zur Referenz passt (Enter am Absatzanfang: der leere Klon steht vorn).
      // Ohne: das erste Vorkommen — die Regel, nach der der Server vergibt.
      const align = function (doc, ref, keepByText) {
        const refIndex = new Map(ref.map(function (r, i) { return [r.bid, i]; }));
        const groups = new Map();
        doc.forEach(function (b) {
          if (b.bid) groups.set(b.bid, (groups.get(b.bid) || []).concat(b));
        });
        groups.forEach(function (list, bid) {
          if (list.length < 2) return;
          const r = ref[refIndex.get(bid)];
          const keeper = (keepByText && r && list.find(function (b) { return b.sig === r.sig; })) || list[0];
          list.forEach(function (b) { if (b !== keeper) b.bid = null; });
        });
        const used = new Set(doc.map(function (b) { return b.bid; }).filter(Boolean));
        const take = function (b, r) { b.bid = r.bid; used.add(r.bid); };
        // Unveränderte Absätze über den Text, möglichst in Reihenfolge.
        let last = -1;
        doc.forEach(function (b) {
          if (!b.bid) {
            const free = function (r) { return !used.has(r.bid) && r.sig === b.sig; };
            const hit = ref.find(function (r, i) { return i > last && free(r); }) || ref.find(free);
            if (hit) take(b, hit);
          }
          if (refIndex.has(b.bid)) last = refIndex.get(b.bid);
        });
        // Geänderte Absätze über die Lage: gleich viele offene Blöcke zwischen
        // denselben Nachbarn (und gleiche Tags) sind dieselben Absätze.
        for (let i = 0; i < doc.length; i++) {
          if (doc[i].bid) continue;
          let end = i;
          while (end < doc.length && !doc[end].bid) end++;
          const from = i === 0 ? -1 : refIndex.get(doc[i - 1].bid);
          const to = end === doc.length ? ref.length : refIndex.get(doc[end].bid);
          const run = doc.slice(i, end);
          const gap = from === undefined || to === undefined ? [] : ref.slice(from + 1, to);
          if (gap.length === run.length && gap.every(function (r, k) {
            return !used.has(r.bid) && r.el.tagName === run[k].el.tagName;
          })) run.forEach(function (b, k) { take(b, gap[k]); });
          i = end;
        }
        doc.forEach(function (b) {
          if (!b.bid) b.bid = newBid();
          if (b.el.getAttribute('data-bid') !== b.bid) b.el.setAttribute('data-bid', b.bid);
        });
      };
      const base = parse(baseHtml), local = parse(localHtml), server = parse(serverHtml);
      align(server.blocks, [], false);
      align(base.blocks, server.blocks, false);
      align(local.blocks, base.blocks, true);
      return { base: base.root.innerHTML, local: local.root.innerHTML, server: server.root.innerHTML };
    },

    // 3-Wege-Block-Merge über das gebündelte block-merge.js (ES-Modul,
    // dynamisch geladen). Von Swift via callAsyncJavaScript aufgerufen.
    // Wirft, wenn kein Bundle vorliegt (Dev-Harness) → Swift wertet das als Konflikt.
    _merge3: async function (baseHtml, localHtml, serverHtml) {
      // Gegen die Dokument-URL auflösen, NICHT als nackter relativer
      // Specifier: diese Funktion steht in einem WKUserScript (at-document-
      // start), und ein relativer `import()` aus einem User-Script hat keine
      // Basis-URL — WebKit wirft „Module name … does not resolve to a valid
      // URL", und JEDER 409 degradierte zum harten Konflikt (am laufenden
      // Client nachgemessen). Ein root-absoluter Pfad (/js/…) bräche
      // dagegen, sobald der Cache-Root nicht der Origin-Root ist —
      // `document.baseURI` deckt beides ab (wie die ./js/…-Imports des
      // Boot-Moduls, die relativ zum Dokument laufen).
      const url = new URL('js/editor/shared/block-merge.js', document.baseURI).href;
      const m = await import(url);
      const docs = this._alignBlockIds(baseHtml, localHtml, serverHtml);
      const res = m.mergeBlocks(docs.base, docs.local, docs.server);
      // Gegenstück für „Server-Stand" in der manuellen Konflikt-Auflösung:
      // jede Kollision → Server, alle übrigen Blöcke bleiben gemergt (die
      // lokalen Änderungen ohne Kollision gehen also nicht verloren).
      const decisions = {};
      res.conflicts.forEach((c) => { decisions[c.bid] = 'remote'; });
      const mergedRemote = m.buildResolvedHtml(res.merged, decisions);
      // Gleich dem Server-Stand (in Block-Normalform verglichen, der Parser
      // wirft Whitespace zwischen Blöcken weg)? Dann gibt es nichts zu pushen.
      const serverNorm = m.parseBlocks(docs.server).map((b) => b.html).join('');
      return {
        merged: m.mergedToHtml(res.merged),
        conflictCount: res.conflicts.length,
        mergedRemote,
        remoteUnchanged: mergedRemote === serverNorm,
      };
    },

    // Offenen Draft sofort persistieren (z. B. bei ⌘S). Der Editor-Autosave
    // läuft entprellt — ein frischer Tastenanschlag liegt also evtl. noch
    // nicht im LocalStore. `__standalone.save()` verwirft den Autosave-Timer
    // und schiebt den aktuellen Stand über die save-Op (→ LocalStore +
    // Outbox). AWAITABLE gehalten (Swift wartet darauf, bevor es den Sync
    // anstösst) — anders als der Fire-and-forget-Event-Bus (`_receive`).
    // Kein offener Editor / kein Bundle → still no-op (kein Wurf).
    _flushSave: async function () {
      const s = window.__standalone;
      if (s && typeof s.save === 'function') { await s.save(); }
      return true;
    },
  };

  // console → Swift-Log (nur Weiterleitung, Original bleibt erhalten).
  ['log', 'info', 'warn', 'error'].forEach((level) => {
    const orig = console[level].bind(console);
    console[level] = (...args) => {
      try { call('log', { level: level === 'warn' ? 'info' : level, message: args.join(' ') }); } catch (_) {}
      orig(...args);
    };
  });
})();
