# „Neue Funktionen in dieser Version“ — je Version, fertig zum Kopieren

Ein Abschnitt pro Store-Version, neueste zuerst, jeweils **Deutsch und
Englisch**. Die Code-Blöcke gehen 1:1 in App Store Connect → *Version → Deutsch
bzw. Englisch → „Neue Funktionen“*. Limit 4000 Zeichen, geprüft von
`scripts/appstore-check-lengths.sh` (liest auch diese Datei).

Zwei Regeln, damit der Text stimmt:

- **Bezug ist die letzte veröffentlichte Store-Version**, nicht der letzte
  Versions-Bump. Zwischen-Bumps (z. B. 3.19) landen im Build der nächsten
  eingereichten Version und sind damit schon draussen — sie gehören **nicht**
  noch einmal in die Notes. Grundlage ist also
  `git log v<letzte-Store-Version>..HEAD` bzw. der Diff der Builds. Welche
  Version zuletzt veröffentlicht ist, sagt `scripts/appstore-status.sh`.
- **Nutzersicht, keine Technik.** Migrationen, Refactorings, Guards und
  Test-Änderungen kommen nicht vor. Wer das lesen will, liest die Commits.

Die Erstversion braucht keinen Text — Apple zeigt „Neue Funktionen“ erst ab dem
ersten Update und lässt das Feld dort leer.

## 3.31 · Deutsch (max. 4000)

```
• Sicherer beim Zusammenführen: Wurde ein Abschnitt gleichzeitig auf zwei Geräten geändert, konnten in seltenen Fällen mit ⏎ neu angelegte Absätze verloren gehen. Das ist behoben
• Lässt sich dein Text beim Verlassen eines Abschnitts nicht speichern, etwa weil der Speicherplatz voll ist, legt ihn die App getrennt ab und übernimmt ihn, sobald es wieder geht. Gelingt auch das nicht, erscheint ein Hinweis mit „Text kopieren“
• Lässt sich die lokale Datenbank nicht öffnen, schreibst du in einer Ersatzdatei weiter; beim nächsten normalen Start wird der Text übernommen
• Abmelden und Server wechseln brechen ab, wenn der offene Abschnitt nicht gesichert werden konnte
• Wurde ein Abschnitt am Server gelöscht, während du noch ungesyncte Änderungen hast, entscheidest du selbst: als neuen Abschnitt anlegen, Text kopieren oder verwerfen
• Ein Abschnitt, der noch nie auf diesen Mac geladen wurde, öffnet sich offline nicht mehr als leere Fläche; stattdessen erscheint ein Hinweis
• Frühere Fassungen: Die Herkunft jeder Fassung ist jetzt lesbar beschriftet. Wurde der Abschnitt inzwischen anderswo geändert, fragt die App vor dem Wiederherstellen nach, und bei einem offenen Konflikt führt sie dich zuerst dorthin
• Synonyme: Bei Wörtern mit mehreren Bedeutungen lassen sich weitere Bedeutungen einblenden
```

## 3.31 · English (max 4000)

```
• Safer merging: when a section was changed on two devices at the same time, paragraphs newly created with ⏎ could be lost in rare cases. This is fixed
• If your text cannot be saved when you leave a section, for example because the disk is full, the app stores it separately and brings it back as soon as it can. If even that fails, a notice with “Copy text” appears
• If the local database cannot be opened, you keep writing in a backup file; the text is brought back at the next normal start
• Signing out and switching servers stop if the open section could not be saved
• If a section was deleted on the server while you still have unsynced changes, you decide: create it as a new section, copy the text or discard it
• A section that was never loaded onto this Mac no longer opens as a blank page when you are offline; you see a notice instead
• Earlier versions: the origin of each version now has a readable label. If the section has been changed elsewhere in the meantime, the app asks before restoring, and if there is an open conflict it takes you there first
• Synonyms: for words with several meanings, you can show further meanings
```

## 3.30 · Deutsch (max. 4000)

```
• Mehr Schutz für deine letzten Anschläge: Wählst du im Abschnitts-Picker den bereits offenen Abschnitt erneut, gehen die zuletzt getippten Zeichen nicht mehr verloren, und eine Änderung von einem anderen Gerät wird nicht mehr eingespielt, während du gerade tippst
• Stürzt die Schreibfläche einmal ab, startet der Editor von selbst neu, statt leer stehenzubleiben
• „Editor-Cache leeren“ und „Lokalen Spiegel zurücksetzen“ sichern vorher deinen Text; das Zurücksetzen gleicht zuerst ab und nennt die Abschnitte, die noch nicht auf dem Server sind
• Abschnitts-Picker: ⌘⌫ löscht den gewählten Abschnitt (mit Rückfrage), ⎋ bringt dich zurück in die Schreibfläche, ⏎ funktioniert auch mit Eingabemethoden für andere Schriften; mit VoiceOver lassen sich Abschnitte direkt umbenennen und löschen
• ⌘N legt einen Abschnitt nicht mehr versehentlich doppelt an; Fehler beim Löschen erscheinen als Hinweis über der Schreibfläche
• ⌘B, ⌘I und ⌘U wirken jetzt auch in Suchfeldern und Dialogen dort, wo der Cursor steht
• Die Synonym-Hilfe lässt sich ohne Neustart ein- und ausschalten
• Frühere Fassungen: mit Tastatur und VoiceOver bedienbar, „Erneut versuchen“ nach einem Fehler, Datumsangaben in der App-Sprache
• Konflikt-Fenster: Trennlinien (Szenenwechsel) sind jetzt sichtbar; „Server-Stand“ lässt sich erst wählen, wenn der Vergleich geladen ist
• Abmelden fragt vorher nach; das Lektorat lässt sich jederzeit abbrechen
• Bessere Lesbarkeit: kräftigere Kontraste bei Hinweisen, im leeren Zustand und im Abschnitts-Picker
• Mehr Sicherheit: eingefügte Bilder von fremden Webseiten werden in der Schreibfläche nicht mehr nachgeladen (sie bleiben im Text erhalten)
```

## 3.30 · English (max 4000)

```
• Better protection for your last keystrokes: choosing the already open section again in the section picker no longer loses what you just typed, and a change from another device is no longer applied while you are typing
• If the writing area ever crashes, the editor restarts on its own instead of staying blank
• “Clear editor cache” and “Reset local mirror” save your text first; resetting syncs beforehand and lists the sections not yet on the server
• Section picker: ⌘⌫ deletes the selected section (after asking), ⎋ takes you back to the writing area, ⏎ also works with input methods for other scripts; with VoiceOver you can rename and delete sections directly
• ⌘N no longer creates a section twice by accident; errors while deleting appear as a notice above the writing area
• ⌘B, ⌘I and ⌘U now also work in search fields and dialogs, wherever the cursor is
• Synonym help can be switched on and off without restarting
• Earlier versions: usable with keyboard and VoiceOver, “Try again” after an error, dates in the app language
• Conflict window: horizontal rules (scene breaks) are now visible; “Server version” can only be chosen once the comparison has loaded
• Signing out asks for confirmation first; proofreading can be cancelled at any time
• Easier to read: stronger contrast for notices, the empty state and the section picker
• More secure: images pasted from other websites are no longer loaded in the writing area (they stay in your text)
```

## 3.29 · Deutsch (max. 4000)

```
• Dein Text ist schneller auf dem Server: kurz nach dem Speichern, sobald du in eine andere App wechselst oder den Laptop zuklappst, und beim Beenden mit ⌘Q wird noch einmal abgeglichen. Wer danach auf einem anderen Gerät weiterschreibt, findet den neuesten Stand vor
• Läuft die App im Hintergrund, bleibt sie in ruhigerem Takt auf dem Laufenden, statt den Abgleich ganz anzuhalten
• Kommt eine Änderung von einem anderen Gerät in den offenen Abschnitt, bleiben Cursor-Position und „Widerrufen“ erhalten
• Weniger Konflikt-Fenster: Lassen sich gleichzeitige Änderungen sauber zusammenführen, übernimmt das jetzt auch der Server — das Fenster erscheint nur noch, wenn wirklich derselbe Absatz auf beiden Seiten geändert wurde
• Die Schreibzeit zählt nur noch, solange die App vorne ist
• Frühere Fassungen: angeheftete Fassungen sind mit einer Nadel und ihrem Namen markiert, wiederhergestellte Fassungen heissen „Wiederhergestellt“
```

## 3.29 · English (max 4000)

```
• Your text reaches the server sooner: shortly after saving, as soon as you switch to another app or close the laptop, and once more when quitting with ⌘Q. Whoever continues on another device finds the latest version
• While the app is in the background it keeps up at a calmer pace instead of stopping sync altogether
• When a change from another device arrives in the open section, your cursor position and “Undo” are kept
• Fewer conflict windows: if simultaneous changes can be merged cleanly, the server now takes care of it too — the window only appears when the very same paragraph was changed on both sides
• Writing time now only counts while the app is in front
• Earlier versions: pinned versions show a pin and their name, restored versions are labelled “Restored”
```

## 3.28 · Deutsch (max. 4000)

```
• Schlechte Verbindung im Zug oder im Funkloch, Laptop mitten im Hochladen zugeklappt: Kommt die Bestätigung des Servers nicht an, meldet die App beim nächsten Abgleich keinen Konflikt mehr mit deinem eigenen Text — sie erkennt ihren eigenen Stand und schreibt einfach weiter
• Änderungen von einem anderen Gerät werden dabei weiterhin sicher erkannt und nie still überschrieben
• Konflikt auflösen: „mein Stand“ oder „Server-Stand“ gilt jetzt nur noch für die Absätze, die auf beiden Geräten geändert wurden — alle übrigen Änderungen beider Seiten bleiben erhalten, statt verworfen zu werden. Das Konflikt-Fenster sagt das jetzt auch ausdrücklich
• Braucht der Editor eine neuere App-Version, sagt die App das jetzt klar („App-Update nötig“ über der Schreibfläche und in Einstellungen ▸ Konto) — und schreibt bis dahin mit dem bewährten Editor weiter
• Die Tagesanzeige in der Werkzeugleiste („… Wörter · … Zeichen heute“) zeigt wieder die richtigen Zahlen
```

## 3.28 · English (max 4000)

```
• Patchy connection on the train, laptop closed mid-upload: if the server's confirmation never arrives, the app no longer reports a conflict with your own text on the next sync — it recognises its own version and simply carries on
• Changes from another device are still reliably detected and never silently overwritten
• Resolving a conflict: choosing “mine” or “server” now only applies to paragraphs changed on both devices — all other changes from either side are kept instead of being discarded. The conflict window now says so explicitly
• If the editor needs a newer version of the app, the app now says so clearly (“App update required” above the writing area and in Settings ▸ Account) — and keeps writing with the proven editor until then
• The daily counter in the toolbar (“… words · … chars today”) shows the correct numbers again
```

## 3.27 · Deutsch (max. 4000)

```
• Schlechte Verbindung im Zug oder im Funkloch, Laptop mitten im Hochladen zugeklappt: Kommt die Bestätigung des Servers nicht an, meldet die App beim nächsten Abgleich keinen Konflikt mehr mit deinem eigenen Text — sie erkennt ihren eigenen Stand und schreibt einfach weiter
• Änderungen von einem anderen Gerät werden dabei weiterhin sicher erkannt und nie still überschrieben
• Konflikt auflösen: „mein Stand“ oder „Server-Stand“ gilt jetzt nur noch für die Absätze, die auf beiden Geräten geändert wurden — alle übrigen Änderungen beider Seiten bleiben erhalten, statt verworfen zu werden. Das Konflikt-Fenster sagt das jetzt auch ausdrücklich
```

## 3.27 · English (max 4000)

```
• Patchy connection on the train, laptop closed mid-upload: if the server's confirmation never arrives, the app no longer reports a conflict with your own text on the next sync — it recognises its own version and simply carries on
• Changes from another device are still reliably detected and never silently overwritten
• Resolving a conflict: choosing “mine” or “server” now only applies to paragraphs changed on both devices — all other changes from either side are kept instead of being discarded. The conflict window now says so explicitly
```

## 3.26 · Deutsch (max. 4000)

```
• Konflikt auflösen: „mein Stand“ oder „Server-Stand“ gilt jetzt nur noch für die Absätze, die auf beiden Geräten geändert wurden — alle übrigen Änderungen beider Seiten bleiben erhalten, statt verworfen zu werden
• Das Konflikt-Fenster sagt das jetzt auch ausdrücklich
```

## 3.26 · English (max 4000)

```
• Resolving a conflict: choosing “mine” or “server” now only applies to paragraphs changed on both devices — all other changes from either side are kept instead of being discarded
• The conflict window now says so explicitly
```

## 3.25 · Deutsch (max. 4000)

```
• „Buch exportieren …“ erzeugt die Markdown-Datei jetzt mit demselben Export wie die Web-App — gleiche Formatierung, egal wo du exportierst
• Vor dem Export werden deine letzten Änderungen gesichert und hochgeladen; Abschnitte, die noch nicht synchronisiert werden konnten, nennt der Hinweis nach dem Export ausdrücklich. Der Export braucht dafür eine Verbindung zum Server — ohne Netz erscheint eine klare Meldung, bevor du einen Speicherort wählst
• Zuverlässigerer Abgleich: Änderungen von einem anderen Gerät überschreiben nichts mehr, was du gerade tippst, sondern werden mit deinem Stand zusammengeführt
• Beim Abmelden und beim schnellen Wechsel zwischen Abschnitten gehen keine eben getippten Zeichen mehr verloren
• „Frühere Fassungen …“ (⌘⇧R): eine wiederhergestellte Fassung bleibt verlässlich stehen, auch wenn noch Änderungen offen waren — dein bisheriger Stand wird vorher selbst als Fassung gesichert
• „Heute geschrieben“ zählt nur noch, was du selbst tippst — Änderungen von anderen Geräten fliessen nicht mehr ein
• Lässt sich ein Abschnitt wegen eines Serverfehlers nicht synchronisieren, sagt die App das jetzt und versucht es erneut
• Lektorat: Abbrechen funktioniert zuverlässig, auch direkt nach dem Start
• Kleinere Korrekturen: ⏎ im Dialog „Neuer Abschnitt …“ öffnet nicht mehr versehentlich einen Abschnitt im Picker; nach dem Wiederöffnen des Schreibfensters (⌘0) ist die Werkzeugleiste wieder da
```

## 3.25 · English (max 4000)

```
• “Export Book …” now creates the Markdown file with the same export as the web app — identical formatting wherever you export
• Before exporting, your latest changes are saved and uploaded; sections that could not be synced yet are named explicitly in the notice after the export. Exporting therefore needs a connection to the server — without one you get a clear message before choosing where to save
• More reliable sync: changes from another device no longer overwrite what you are typing; they are merged with your version instead
• Signing out or switching quickly between sections no longer loses the characters you just typed
• “Earlier Versions …” (⌘⇧R): a restored version now reliably stays in place, even if changes were still pending — your previous text is saved as a version first
• “Written today” only counts what you type yourself — changes from other devices no longer add to it
• If a section cannot be synced because of a server error, the app now tells you and tries again
• Editorial review: cancelling works reliably, even right after starting
• Smaller fixes: ⏎ in the “New Section …” dialog no longer opens a section in the picker by accident; the toolbar is back after reopening the writing window (⌘0)
```

## 3.24 · Deutsch (max. 4000)

```
• „Buch exportieren …“ erzeugt die Markdown-Datei jetzt mit demselben Export wie die Web-App — gleiche Formatierung, egal wo du exportierst
• Vor dem Export werden deine letzten Änderungen gesichert und hochgeladen; Seiten, deren Änderungen noch nicht synchronisiert werden konnten, nennt der Hinweis nach dem Export ausdrücklich
• Der Export braucht dafür eine Verbindung zum Server — ohne Netz erscheint eine klare Meldung, bevor du einen Speicherort wählst
```

## 3.24 · English (max 4000)

```
• “Export Book …” now creates the Markdown file with the same export as the web app — identical formatting wherever you export
• Before exporting, your latest changes are saved and uploaded; pages whose changes could not be synced yet are named explicitly in the notice after the export
• Exporting therefore needs a connection to the server — without one you get a clear message before choosing where to save
```

## 3.23 · Deutsch (max. 4000)

```
• Sync-Verbesserung: Seiten, die beim Öffnen nachgeladen wurden, werden jetzt zuverlässig synchronisiert
• Einstellungen ▸ Konto: „Lokalen Spiegel zurücksetzen" baut den lokalen Speicher frisch vom Server auf — hilfreich, wenn der Sync mal hakt
```

## 3.23 · English (max 4000)

```
• Sync improvement: pages loaded on demand are now synced reliably
• Settings ▸ Account: "Reset local mirror" rebuilds the local storage fresh from the server — helpful when sync gets stuck
```

## 3.22 · Deutsch (max. 4000)

```
Widerrufen (⌘Z) arbeitet jetzt in kleinen Schritten — Satz für Satz statt alles seit dem letzten Mausklick.

• ⌘Z nimmt einzelne Sätze zurück, ⌘⇧Z setzt sie wieder ein; nach einer grösseren Rücknahme erscheint kurz ein Hinweis mit dem Rückweg
• Neu: „Frühere Fassungen …“ (⌘⇧R) zeigt die gespeicherten Fassungen der offenen Seite samt Vorschau — Wiederherstellen legt selbst eine Fassung an, es geht also nichts verloren
• Seiten verwalten ohne Umweg über den Browser: „Neue Seite …“ (⌘N) sowie Umbenennen und Löschen direkt im Seiten-Picker (⌘O)
• Neu: „Buch exportieren …“ schreibt das ganze Buch als eine Markdown-Datei — offline, aus dem Stand auf deinem Mac
• Der Seiten-Picker zeigt, wie viel auf einer Seite steht: Zeichen- und Wortzahl je Seite plus Summe, einstellbar über „Zählwert im Seiten-Picker“
• Beim Beenden mit ⌘Q wird der zuletzt getippte Satz noch gesichert
• Einstellungen ▸ Konto: „Diagnose kopieren“ legt einen Zustandsbericht für Support-Anfragen in die Zwischenablage — ohne Token, ohne Text aus dem Manuskript
```

## 3.22 · English (max 4000)

```
Undo (⌘Z) now works in small steps — sentence by sentence instead of everything since your last mouse click.

• ⌘Z takes back single sentences, ⌘⇧Z puts them back; after a larger undo a short notice shows the way back
• New: “Earlier Versions …” (⌘⇧R) lists the saved versions of the open page with a preview — restoring saves a version of its own, so nothing is lost
• Manage pages without detouring to the browser: “New Page …” (⌘N) plus rename and delete right in the page picker (⌘O)
• New: “Export Book …” writes the whole book as a single Markdown file — offline, from the copy on your Mac
• The page picker shows how much is on a page: characters and words per page plus a total, configurable via “Count in the page picker”
• Quitting with ⌘Q saves the sentence you just typed
• Settings ▸ Account: “Copy diagnostics” puts a status report for support requests on the clipboard — no token, no text from your manuscript
```

## 3.21 · Deutsch (max. 4000)

```
Der Seiten-Picker (⌘O) zeigt jetzt, wie viel auf einer Seite steht.

• Zeichen- und Wortzahl an jeder Seite, dazu eine Summe über alle angezeigten Seiten
• Neue Einstellung „Zählwert im Seiten-Picker“: Zeichen, Wörter, beides oder aus
• Unbeschriebene Seiten sind als „leer“ markiert, und ein feiner Punkt zeigt, dass eine Seite noch auf den Sync wartet
• Gezählt wird der Stand auf deinem Mac; Seiten, die noch nie geladen wurden, zeigen „—“ statt einer erfundenen Null
```

## 3.21 · English (max 4000)

```
The page picker (⌘O) now shows how much is on each page.

• Character and word count on every page, plus a total across the pages shown
• New setting “Count in the page picker”: characters, words, both, or off
• Blank pages are marked “empty”, and a small dot shows that a page is still waiting to sync
• The counts come from the copy on your Mac; pages that were never loaded show “—” instead of a made-up zero
```

## 3.20 — Erstveröffentlichung (kein Text nötig)

Erste Fassung im Mac App Store (Build 42, `READY_FOR_SALE`). „Neue Funktionen“
bleibt leer. Enthalten war ausser dem vollen Funktionsumfang alles, was die drei
App-Review-Runden gefordert haben:

- Kein falscher Hinweis „Token ungültig oder widerrufen“ mehr beim ersten Start
  ohne bestehende Anmeldung (3.19).
- Fenster → „Schreibfenster“ (⌘0) öffnet das geschlossene Hauptfenster wieder
  (Guideline 4 – Design, 3.20).
- Konto löschen in der App (Guideline 5.1.1(v)), Store-Kategorie
  Produktivität, macOS 14 als Mindestversion.

**Archiv** — der Text, der für die Erstversion vorbereitet war (aus
`listing-de.md`/`listing-en.md`, dort nicht mehr geführt). Nicht wiederverwenden,
er beschreibt den Grundumfang, nicht ein Update:

```
Erste Fassung im Mac App Store.

• Ablenkungsfreier Schreibmodus für genau eine Seite, voll offline-fähig
• Lokaler Speicher mit Hintergrund-Sync zu deinem Schreibwerkstatt-Konto
• Schreibmaschinen-Modus, Fokus-Abdunklung und einstellbare Typografie
• Rechtschreibprüfung, Synonyme (⌘⇧S) und Anführungszeichen-Normalisierung
• Wortzahl, Tagesziel und Schreibzeit
• Deutsch und Englisch
```

```
First release on the Mac App Store.

• Distraction-free writing mode for exactly one page, fully offline-capable
• Local storage with background sync to your Schreibwerkstatt account
• Typewriter mode, focus dimming and adjustable typography
• Spell checking, synonyms (⌘⇧S) and quotation-mark normalisation
• Word count, daily goal and writing time
• German and English
```
