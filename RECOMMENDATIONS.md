# Рекомендации по проекту iide

## P0 — Нужно исправить сейчас

### 1. ~~`DocumentManager.documents` пересоздаёт HashMap на каждом обращении~~ ✅ Исправлено

Переиспользование одного `HashMap` вместо аллокации нового на каждом вызове. Геттер всегда пересобирает содержимое из текущего состояния grid, но `_documents.clear()` + повторное заполнение дешевле `new HashMap`. Кэширование невозможно — Panel не предоставляет надёжных сигналов об изменении набора вкладок.

### 2. Утечки сигналов: нет `disconnect` в деструкторах

- `SourceView` (строки 189-251) — подключает 6+ сигналов, нигде не отключает.
- `SourceDocument` (строки 21-36) — подключает `buffer.insert_text` и `buffer.delete_range`, нет отключения.
- `BaseTreeSitterHighlighter` — нет отключения `buffer.changed` и `buffer.notify["style-scheme"]` в деструкторе.

При пересоздании объектов (закрытие/открытие вкладки) старые обработчики могут сработать.

**Решение:** Добавить `disconnect_signals()` в деструкторы всех трёх классов.

---

## P1 — Важно для стабильности

### 3. Дублирование кода: `RpcProcess` vs `TcpProcess`

`src/Services/JsonRpc/RpcProcess.vala` и `src/Services/JsonRpc/TcpProcess.vala` — ~80% идентичного кода: очередь записи, парсинг `Content-Length`, барьер завершения. Единственное отличие — канал I/O (subprocess vs socket). Общий интерфейс `RpcTransport` уже введён, но фрейминг и очередь в каждом классе продублированы (236 и 209 строк).

**Решение:** Вынести общую логику в `BaseRpcTransport` (реализующий `RpcTransport`), оставив подклассам только канал I/O — `init_channel()`.

### 4. Дублирование: `LspClient` и `DapClient`

Оба класса реализуют одинаковый паттерн `Promise + pending_requests HashMap + cancellable`. `LspClient` — 1200+ строк, `DapClient` — почти идентичная структура запросов.

**Решение:** Общий базовый класс `RpcClient` с транспортом, промисами и диспетчеризацией ответов.

### 5. ~~Toggle-действия не синхронизируются с диалогом настроек~~ ✅ Исправлено (ветка fix-sync-settings)

4 одинаковых TODO в `src/application.vala:288, 587, 617, 647` — переключатели minimap/номеров строк/диагностики/folding не обновляются при изменении настроек из Preferences.

**Решение (реализовано):** централизованно — `AppActionsManager` слушает `GSettings::changed`
и синхронизирует `state` toggle-экшенов по ключу (соглашение: id экшена == имя ключа схемы,
ключ сверяется через `has_key`). `AppAction.update_state` стал идемпотентным (гейт по значению) —
без этого цепочка «GSettings→экшен→state_changed→set_boolean→GSettings» замкнулась бы в цикл;
GSettings к тому же не переизлучает `changed` при записи равного. Ручные `update_state` из
PreferencesDialog теперь избыточны (их покрывает GSettings-слушатель), оставлены как безопасные.
A/B на живом экземпляре (схема зарегистрирована в ~/.local): внешний `dconf write show-minimap`
→ обработчик переводит state, закрытие окна переносит значение в dconf.

---

## P2 — Качество кода

### 6. God-класс: `BaseTreeSitterHighlighter` (924 строки)

`src/Services/TreeSitter/BaseTreeSitterHighlighter.vala` — парсинг, рендеринг, фолдинг, селекция, хлебные крошки, скобочные пары, оглавление. Auto-pairing живёт здесь, а не в `SourceView`.

**Решение:** Разделить на `TreeSitterParser`, `TreeSitterRenderer`, `TreeSitterFolding`. Auto-pairing перенести в `SourceView` или отдельный `InputHandler`.

### 7. God-класс: `LspClient` (1800+ строк)

`src/Services/LSP/LspClient.vala` — жизненный цикл процесса, JSON-RPC фрейминг, парсинг capabilities, diagnostics, completion, hover, definition, formatting, code actions, pull diagnostics.

**Решение:** Разбить на транспорт + протокол + фичи-модули.

### 8. Hardcoded параметры форматирования

`src/Services/LSP/LspDocumentClient.vala:329-330` — `tab_width = 4`, `use_spaces = true` захардкожены вместо чтения из `SettingsService` или конфига языка.

**Решение:** Добавить чтение из `SettingsService` с fallback на значение по умолчанию.

### 9. `LspDocumentClient` — нет дедупликации syncer'ов

`src/Services/LSP/LspDocumentClient.vala:33-37` — `register_lsp_clients()` создаёт новые `LspClientSyncer` без проверки на дубли. Повторный вызов = дублирование syncer'ов.

**Решение:** Проверять наличие существующего syncer перед созданием нового.

---

## P3 — Чистота кода

### 10. Остаточный debug-логging в продакшене

- `SourceView.vala:530` — `message ("MIME: _ " + mime_type);`

> `application.vala:512` (MIME) и `LspClient.vala:436` (`!!!handle_incoming_notification`) — исправлены: лог от `handle_incoming_notification` заменён на JSON-RPC диспетчер `handle_payload`/`handle_server_request` (LspClient.vala:411-457).

**Решение:** Заменить на `LoggerService` или удалить.

---

## Знания — LSP: уроки clangd / code actions

Накоплено в ходе отладки code actions (clangd, ruff, basedpyright). Компиляция — единственная верификация, поэтому поведение серверов проверялось отдельными харнессами (Python-скрипт: `initialize` + `didOpen` + `codeAction` поверх stdio).

### 1. clangd шлёт code actions не только как `edit`

Часть действий («Apply fix: remove #include directive») clangd возвращает как **Command**: `{command: "clangd.applyFix", arguments: [{changes: {...}}]}`, где готовый WorkspaceEdit лежит в `arguments[0]`, а поле `edit` отсутствует. Такое поведение — следствие того, что iide **не объявляет** `codeActionLiteralSupport`/`resolveSupport` в initialize (шаблон в `LanguageRegistry.DEFAULT_LANGUAGES_JSON`).

- `parse_code_action` (LspClient.vala:1634) покрывает **три** формата правок: `edit.changes`, `edit.documentChanges` и `command.arguments[0]` как WorkspaceEdit (`parse_workspace_edit_into`, LspClient.vala:1678), плюс сохраняет `data` для `codeAction/resolve`.
- **При написании тест-харнесса копируй точный initialize-шаблон из `LanguageRegistry`, а не «идеальный» по спецификации.** Ранний харнесс объявлял `codeActionLiteralSupport`/`resolveSupport` — clangd присылал правки инлайн в `edit`, что вводило в заблуждение и не соответствовало реальному клиенту.

### 2. На запросы сервера (id + method) отвечать обязательно

По JSON-RPC клиент обязан ответить даже на неизвестный запрос. Диспетчер `handle_payload`/`handle_server_request` (LspClient.vala:411-457): `workspace/applyEdit` → `session.document_manager.apply_edits_to_file`, `workspace/configuration`/`workspace/workspaceFolders` → дефолты, остальное — ack `null`. Новые обработчики не должны бросать запрос без ответа.

### 3. `completionItem/resolve` — только при наличии `data`

Спецификация разрешает resolve лишь для элементов, у которых есть поле `data`. Gate `has_member ("data")` перед вызовом сохраняется.

### 4. Попап code actions

`Gtk.ListBox.row_activated` может не срабатывать по клику — активация продублирована `Gtk.GestureClick.released` на каждой строке (CodeActionsPopup.vala). Guard `applied` защищает от двойного применения; `Esc` и focus-leave закрывают попап.

### 5. Отладка

Домены логов: `LCA` — получение/применение правок (LspClient.vala/`SourceView.show_code_actions_menu`), `LCA-POPUP` — активация действия (CodeActionsPopup.vala). Файл лога — `~/.local/share/iide/iide.log`.

### 6. Известное ограничение: гейт «нет диагностик на строке»

`show_code_actions_menu` (SourceView.vala:918-921) ранне-возвращается, если на текущей строке нет диагностик. Из-за этого **source/refactor-действия не показываются**, если сервер отдаёт их и с пустыми диагностиками — например, ruff всегда отвечает «Fix all auto-fixable problems» и «Organize imports». Проверено харнессом: при `context.diagnostics: []` ruff возвращает 2 source-действия, clangd — 0 (регрессии нет).

**Решение (когда понадобится):** слать запрос с пустым массивом диагностик, если `collect_raw_diagnostics_for_line` вернул `null`.

---

## Срез ревизии 26.11.2026

### Закрыто в этом срезе

- Предупреждения valac уровня Vala — нулевые (коммит «Чистка предупреждений valac»):
  null-гейты в DocumentManager, удалён мёртвый LspWriteWaiter и недостижимый catch в
  workspace/applyEdit (json-glib в vapi не бросает GLib.Error — проверка структуры через
  get_node_type вместо try/catch), marks_service → get_mark_services() (массив не может
  быть GObject-свойством), Predicate вместо экспериментальной локальной функции,
  удалены мёртвый on_ui_cursor_changed (DapCallStack) и неиспользуемая переменная
  (LspServerRow), убран debug `message("MIME: ...")` (SourceView:530, п3-P3#10 закрыт).
- CI: `.github/workflows/build.yml` (Fedora:latest: vala 0.56, gtk4 4.24, libpanel 1.10.4).
  Нюанс окружения: openh264 (weak-dep gstreamer) не качается с некоторых зеркал →
  `--setopt=install_weak_deps=False --exclude="openh264*"`.
- Репозиторий: .gitignore заполнен; repomix-output.* и test_temp/ сняты с трекинга
  (файлы на диске). История не переписана: в истории остаются blob'ы .cache/clangd
  до 23 МБ (~.git 843 МБ) — очистка только через git filter-repo + force-push.
- A/B смоук: стартовые Gtk-CRITICAL (6× box_append, 6× create_pango_layout,
  1× image_set_from_icon_name) существовали ДО чистки — не регрессия, но и не норма:
  это баги инициализации виджетов (повторный append, layout на не-виджете), требующие
  отдельной починки. ЗАКРЫТО веткой fix-leaks (см. ниже).
- P0#2 утечки закрыты (ветка fix-leaks, коммит «Память: починены утечки закрытых
  вкладок редактора»): анализ сгенерированного C показал, что valac 0.56 сам ставит
  g_signal_connect_object для лямбд с единственным capture=this; протекали лямбды
  с захватом локалей/параметров (strong-блок g_signal_connect_data) и strong
  back-link поля (SaveDelegate/LspDocumentClient/LspClientSyncer/
  BaseTreeSitterHighlighter/RenamePreviewDialog → выкуплены в unowned). В графе
  вкладки ноль g_signal_connect_data. Попутно: стартовые Gtk-CRITICAL 13→0
  (порядок вставки гаттера номеров строк, двойной append label в BreadcrumbFileSegment,
  мёртвое DapToolbar.start_continue_image).
  НЕ проверено: полный цикл открыть/закрыть много раз (нужна ручная/UI-проверка).

### Открытое из старого (проверено глазом, ни один пункт не тронут)

- P1#3: общая база `BaseRpcTransport` не сделана (RpcProcess/TcpProcess дублируют
  фрейминг Content-Length, очереди записи, барьеры завершения).
- P1#5: 4× TODO «handle changing state from preferences dialog» (application.vala).
- P2#6/#7 god-классы: LspClient ~1800 строк, BaseTreeSitterHighlighter 924.
- P2#8: захардкоженные tab_width=4/use_spaces=true (LspDocumentClient.vala:329).

### Новое открытое (26.11.2026)

- Сильные замыкания (g_signal_connect_data) остались только вне графа вкладок и
  ограничены жизнью окна/синглтонов: PreferencesDialog (6), AppActionsManager (4),
  TerminalView (3), DapToolbar (3, привязки к живучему DapService), window (2),
  ProjectView/ProjectPanel (по 2), FileOperationsService (2), WelcomeDialog,
  DiagnosticsPanel, поисковые движки (по 1), LspService, DocumentManager (невинные:
  this-менеджер и одноразовые async-колбэки), DapService, application (по 1).
  Аналогичный разбор им не противопоказан, но текучесть вкладок они не блокируют.
- ~~iide не умеет запуск из CLI с файлом (GApplication без HANDLES_OPEN) — при
  `iide file.c` GLib-GIO-CRITICAL "can not open files".~~ Закрыто (ветка fix-cli-open, 04.12.2026):
  флаг HANDLES_OPEN + override `Application::open()`; инициализация дисплея (иконки/CSS/шрифты)
  перенесена из activate() в startup() — при запуске с файлами activate() не вызывается, и без
  переноса окна остались бы без стилей. Семантика: файлы → вкладки активного (или нового) окна;
  первый аргумент-каталог → проект (как выбор в WelcomeDialog); файл без сохранённого проекта →
  окно с корнем в папке файла, настройки не меняются (проект не грузится — осознанный v1-компромисс).
  В .desktop добавлен %U. Смоук×5 (холодный+файлы, второй экземпляр, каталог в живое окно,
  холодный+каталог, файл без сохранённого проекта) — GLib-GIO-CRITICAL ноль, файлы открываются.

- (pre-existing, вскрыт смоуком CLI) WindowSession.current_project_root присваивается один раз —
  в конструкторе Window; open_project_folder() его не обновляет. При смене проекта в живом окне
  (меню OpenProjectAction или аргумент-каталог `iide <dir>` в запущенный экземпляр) корень сессии
  остаётся старым: заголовок окна, каталог .iide, lsp.json и workspace.json резолвятся по
  ПРЕЖНЕМУ проекту (проверено: «Created internal .iide/» для нового проекта отработал по старому
  пути). Направление починки: обновлять session.current_project_root в начале open_project_folder().

- Deprecated-наследие GTK: Gtk.TreeView/TreeStore/CellRenderer целиком в
  DapVariablesWidget и DapCallStackWidget (~38 упоминаний, из GTK5 уйдут),
  gtk_widget_show/hide местами, translate_coordinates (ProjectView:316),
  gtk_source_gutter_lines_get_line_yrange (3 гаттера).
- metainfo.xml.in — нет, это пустой шаблон: example.org-URL, tld.vendor,
  "No description", summary-заглушка. Flatpak-манифест: url file:///home/kai/Projects.
  Для Flathub невалидно. po/LINGUAS пуст — переводов нет.
- LoggerService: iide.log без ротации и лимита (каждая строка — отдельный append_to).
- LspClientSyncer.add_change: пустой «TODO: merge changes» — неслиянные range-правки
  на каждый батч в INCREMENTAL-режиме.
- BaseTreeSitterHighlighter.vala:244 gcc: `result` may be used uninitialized —
  стоит проверить реальный путь инициализации.
- PythonIndenter.vala:94,101 и BaseTreeSitterHighlighter.vala:494-506 gcc:
  «statement with no effect» — вероятно, потерянные выражения (ожидались вызовы/присваивания).
- symbols/export_glyph.py пишет symbols.css В ДЕРЕВО ИСХОДНИКОВ (relative to script dir),
  а symbols/symbols.css — отслеживаемый git файл; в custom_target объявлены только
  gresource.xml и gen_icons. Сейчас побайтово совпадает → git status чист, но при
  рассогласовании генерации каждое дерево сборки будет грязным, а на read-only
  дереве (sandbox/CI) сборка падает. Починка: писать в build-каталог, добавить в
  output custom_target, symbols.css из трекинга убрать.
- CI-зависимости кодогена: export_glyph.py — PEP 723 скрипт (uv shebang), но meson
  зовёт его plain python3 → нужны системные python3-cairo и python3-gobject
  (в workflow добавлены).
- Настройки и режим «без установки схемы» (проверено стендом на glib 2.90): при зарегистрированной
  в штатном поиске схеме (`gsettings list-schemas` видит iide) полный цикл работает — чтение dconf,
  записи с персистом, долёт внешних изменений. В fallback-режиме (схема только через from_directory
  из `build/data`) чтение и локальные записи работают, но долетание ВНЕШНИХ изменений нестабильно:
  один стенд их принял, другой — нет (нужен повторный тест актуальным бинарём; ранние наблюдения
  были сделаны на устаревшем бинаре и в вывод не идут). Практический вывод: для стабильности
  регистрировать gschemas.compiled в ~/.local/share/glib-2.0/schemas при сборке
  (или явно звать install-скрипт).

## Срез ревизии 27.11.2026

### Выяснено: перетаскивание панелей в сплит-индикаторы — косяк Hyprland, не iide

Прежняя закрытая задача «DnD/split — upstream issue» наконец добита конкретным диагнозом.

- Механизм DnD в libpanel 1.10.4 полностью живой: drag-source — ручка
  перетаскивания в заголовке фрейма (`panel-frame-header-bar.ui/.c`, GtkDragSource,
  кидает контентом `PanelWidget`, + paintable-иконка) и полноценные drop-обработчики
  в crosshair-зонах (`PanelDropControls.on_drop_target_drop_cb` — перестройка
  колонок/строк `PanelGrid`, вставка фреймов в `PanelPaned`-области дока,
  при этом часть хелперов сетки приватные: `_panel_grid_get_position`,
  `_panel_grid_insert_column`). В iide собственного DnD-кода нет вообще — всё
  делегировано libpanel.
- A/B на идентичном стеке (Arch, GTK 4.24.1, libpanel 1.10.4): на cosmic-comp
  (COSMIC) drag в сплит-индикаторы работает, на Hyprland 0.56.2 — нет.
- Причина подтверждена upstream-фиксом: hyprwm/Hyprland#16808
  «protocols/data-device: fix drag-and-drop action negotiation» — Hyprland выбирал
  DnD-действие только по source, игнорировал preference приёмника и не уведомлял
  source о выборе; из-за этого GTK-пара source↔drop-target не сходилась. PR влит
  в master 13.11.2026, тег v0.57.2 (09.11.2026) его НЕ содержит — архийный
  hyprland 0.57.2-2 собран из этого тега без патчей. Фикс приедет с 0.57.3+.
- Действий на стороне iide не требуется (меню-альтернатива сплитам сознательно
  отклонена: геометрию «между какими фреймами и по какой оси» меню не выражает).
  После обновления hyprland проверка: `libpanel-example` (из пакета libpanel) —
  drag за ручку ≡ в заголовке фрейма до появления индикаторов.
- Попутно в CI добавлены `paths-ignore` (`**.md`, `po/**`) для push/PR —
  прогоны только для изменений, влияющих на сборку.

## Срез ревизии 04.12.2026 (refactor-editor-status)

### Закрыто: per-editor строка статуса переехала в статус-бар окна

`EditorStatusBar` (крошки/поиск/счётчики диагностики/INS-OVR/позиция у каждой
вкладки) удалён целиком; на его месте — `WindowEditorStatusBar`
(src/Widgets/TextView/WindowEditorStatusBar.vala), посадка в
`statusbar.add_prefix(150, …)` templates-ного `PanelStatusbar` окна.
Бонус: +высота редактора в каждом фрейме (строка в ~30px из вкладки убрана).

- Ретаргет: цель бара — `TextView` в фокусе (`EventControllerFocus.enter` на
  каждом TextView → `Window.on_editor_focus_in`); закрытие активной вкладки →
  синхронная чистка + ре-таргет на новый активный через `Idle`. Соседние сплиты
  бар не переписывают: толчки из TextView идут через методы окна с фильтром
  `editor_bar.active_view == tv`.
- Каждый TextView остаётся источником своего состояния (per-view кэши:
  `last_crumbs`, `last_position_text`, `diag_stats` по серверам) — бар при
  смене цели снимает подписки (фактически ничего не держит), грузит кэш,
  подписывается снова.
- FindBar один на все редакторы: `SearchSettings` общий (текст запроса/флаги
  живут в нём и переживают смену цели), `SearchContext` — по одному на буфер,
  пересоздаётся в `set_target` (старый уносится вместе со stale-хайлайтами).
  Esc/закрытие — через окно (`Window.close_editor_find`), стек «крошки↔поиск»
  с прежней slide-анимацией — в оконном баре.
- INS/OVR: мёртвый `SimpleAction` + `simple_action_group` + app-акселератор на
  Insert удалены из application.vala (группа никуда не вставлялась, акселератор
  перехватывал бы Insert в VTE/диалогах). Вместо него полноценный
  `app.toggle-overwrite` (AppAction → виден в палитре команд, флапанвает
  `overwrite` целелевого редактора, акселератора нет) + кликабельная кнопка
  INS/OVR в баре. Нативный per-view Insert GtkSource.View не тронут.
- Жизненный цикл (по мотивам среза 26.11): все back-link'и weak/unowned —
  `target` бара (weak), сегменты крошек, `FindBar.source_view`,
  `DiagnosticsBar.source_view`, `DiagnosticsPopover.text_view`. Путь крошек
  пересобирается при каждом ретаргете от `session.current_project_root` —
  после смены проекта путь в баре перестаёт быть протухшим (ремейк известного бага).
- CSS: классы переиспользованы (`editor-status-bar`, `editor-find-bar`,
  `diagnostic-box`); добавлен поджим строк поиска под min-height статусбара —
  Gtk.Stack vhomogeneous меряет обе страницы всегда, без этого бар раздут
  постоянно.
- Попутно закрыт старый UX-геп: **переключение вкладок фрейма не активировало
  ставший видимым редактор** (libpanel при смене visible-child фокус не
  переводит — он остаётся на таббаре). Окно перехватывает `create-frame` и
  на каждый фрейм вешает `notify["visible-child"]` → `view_grab_focus()`
  видимого редактора (фокус → focus-in → ре-таргет бара; закрытие активной
  вкладки теперь тоже уводит фокус в следующую).
  - Продолжение того же гепа (по итогам живой проверки): клик по **уже
    выбранной** вкладке другого фрейма не дёргал вообще никаких сигналов —
    adw 1.10 для выбранного таба не меняет selected_page и фокус в контент
    не уводит; бар продолжал обслуживать редактор прежнего фрейма. Закрыто
    CAPTURE-`GestureClick` на шапке фрейма: любой press по шапке активирует
    видимый редактор этого фрейма (подробности — «Выяснено» ниже).

### Выяснено: PanelStatusbar.add_prefix врёт в docstring (проверено на 1.10.4)

Docstring обещает «чем выше приоритет, тем ближе к началу», но цикл вставки
в `panel-statusbar.c` раскладывает prefix'ы слева направо по **возрастанию**
приоритета: при `lsp(100)` → `global_diag(50)` диагностика оказывается ЛЕВЕЕ LSP.
Поэтому бар сел на `add_prefix(150)`, а не 0, как значилось в плане — иначе он
уезжал бы в самый левый угол перед индикаторами. Итог: [диагностика][LSP][бар].

### Выяснено: создание фреймов в libpanel — сигнал с first-wins аккумуляторомом

Цепочка создания всех фреймов (грид и доки): `PanelGrid` → `PanelDock::create-frame`
(в внутреннем шаблоне DocumentWorkspace подключён cb, который ретранслирует в
`PanelDocumentWorkspace::create-frame`) → vclass-default, делающий
`PanelFrame` + `FrameTabBar` (центр) / `FrameSwitcher` (доки). Аккумулятор —
`g_signal_accumulator_first_wins`: **подключённый обработчик отменяет дефолт и
обязан сам вернуть фрейм** (иначе `g_return_val_if_fail(PANEL_IS_FRAME)`).
В Vala сигнал объявлен не-virtual, переопределить вclass нельзя — поэтому в
window.vala подключён обработчик, дословно воспроизводящий дефолт + навеску
хука. Замыкание хука держит фрейм только unowned-копией (сигнал фрейма владеет
замыканием — strong-захват дал бы цикл). Если когда-нибудь libpanel поменяет
дефолт (свой заголовок/классы фреймов) — этот клон придётся синхронизировать.

### Выяснено: клик по уже выбранной вкладке не активирует редактор (adw 1.10)

Фрейм-табы в libpanel 1.10.4 живут на AdwTabView/AdwTabBar, а в libadwaita
1.10 сам таб-бар — gizmo-`AdwTabBox`, и в нём `handle_click`:
`if (info == selected_tab) can_grab_focus = TRUE; else set_selected_page(...)`
→ для **уже выбранного** таба не меняется selected_page (ни `page-selected`,
ни нашего `notify["visible-child"]`) и фокус уводится на сам виджет таба, а не
в контент. Переключение на ДРУГОЙ таб, наоборот, работает в две стороны: и наш
хук по visible-child, и adw-шный `activate_tab` (grab_focus на child страницы).
Лечится в iide хватом press'а по шапке фрейма (`Gtk.GestureClick`,
CAPTURE — раньше жестов adw): видимый редактор фрейма получает
`view_grab_focus()` → focus-in → ре-таргет бара. Замечание по Vala: в gtk4.vapi
нет `Gtk.EventControllerButton` — для button-press годится только GestureClick
(или EventControllerLegacy); обработчик жеста не захватывает ни header, ни сам
жест strong'ом (жест владеет header'ом, обработчик — замыканием).

### Открытое (проверить вживую на Hyprland — smoke без глаз не сделан)

- Полный чек-лист из плана: вкладки в двух фреймах, закрытие активной (бар не
  висит), find + переключение вкладок (запрос сохраняется, хайлайты пересчитаны),
  peek (бар не угоняется), Insert в редакторе vs фокус в VTE, цикл открыть/закрыть
  ×N на RSS, высота статусбара с открытым поиском, overflow крошек.
- Стартовый smoke сделан (8s, без проекта): CRITICAL = 0; WARNING — легаси
  (`@font-face` в CSS, переименование ngl→gl в новом GTK, и периодический
  «AdwActionRow placed into GtkBox» из `update_lsp_ui` window.vala — левый
  `Gtk.Box` c классом boxed-list вместо Gtk.ListBox, к срезу отношения не имеет,
  кандидат на отдельную чистку).
- Вариант B («search across open editors») — вне этого среза, отдельной веткой
  поверх A; решение за пользователем.

## Срез ревизии 04.12.2026 (search-open-editors)

### Закрыто: семейство поиска получило единое окно быстрого доступа

`QuickAccess` (src/Widgets/QuickAccess.vala): Ctrl+P — quick-open файлов
(пустой запрос — MRU), Ctrl+Shift+P — он же с предзаполном `>` (палитра
команд из AppActionsManager, невыполнимые затемнены). Префиксы режимов, как
в VS Code: `>` команды, `@` символы текущего редактора (Tree-sitter аутлайн,
работает без LSP), `#` workspace-символы (штатный SymbolsSearchEngine),
`:` переход на строку (42 / 42:15 / +/-относительный). Все провайдеры —
второй реализацией крошечного контракта `SearchEngine`, строки рисует общий
`SearchResultItem`, прыжок — штатный `open_document_with_selection`
(для открытого документа = raise+focus+jump, без спец-кода). Плюс к стеку
`SearchWindow` добавлена четвёртая страница «Open Editors»
(`OpenEditorsSearchEngine` — обход `DocumentManager.documents`, читает
буферы в памяти, видит несохранённые правки). Дублирование fuzzy-матчера
(Fzf/Text движки держали две идентичные копии) свёрнуто в `FuzzyMatch`.

- Стиль: Quick Access пересажен на канон попапов проекта — `Gtk.Window` c
  `decorated:false` + CSS-класс (`.quick-access` в style.css, копия recipe'а
  tab-switcher: рамка/скругления/тень рисует блок). Adw.Window добавлял
  палитре только CSD-заголовок, который ей не нужен. Плотность рядов
  поджата CSS: `margin` в CSS перебивает widget-margin'ы виджета
  (у SearchResultItem они 6px, для палитры оставлено 2px).
- `SearchResult.mono_preview`: строки **контента** (текстовый поиск,
  «Open Editors», превью «:») помечаются движками и рисуются `.monospace`
  (утилитарный класс libadwaita); имена файлов/символов/команд — UI-шрифтом.
- Попутно закрыт реальный баг `SearchResultsView`: `ListView` переиспользует
  row-виджеты, а `bind_search_result` дописывал иконку в `icon_box`, не снимая
  старую — при повторных поисках (страница Symbols в SearchWindow) иконки
  копились в столбик. Правило на будущее: в `factory.bind` обязаны чистить всё,
  что добавили сами (иконки) и всё, что навесили (css-классы) — bind вызывается
  на переиспользованном ряду повторно.
- Пороги запросов у страниц и палитры осознанно разные: guard «<3 символов»
  живёт на уровне `SearchPage` (src/Widgets/Find/SearchPage.vala), а не
  движков. В QuickAccess он снят намеренно (fzf/команды работают и с 1-2
  буквами), но `#` пустой запрос на LSP не отправляется вообще:
  workspace/symbol с пустым/коротким запросом возвращает десятки тысяч
  позиций — список режется общим потолком (MAX_LIST=100).
- Отмена устаревших ответов: generation-гард лишь выбрасывает результат, но
  тормозящий LSP-запрос «дожидается» впустую — нужен реальный `Cancellable`
  предыдущего прогона. Нюанс Vala: поле cancellable в асинхронном теле нельзя
  читать после `yield` (следующий прогон его переприсваивает) — копия в локал.

### Выяснено: в gtk4.vapi нет `Gtk.ListStore`

`Gtk.ListStore` — класс gtk3; в GTK4 модель — `GLib.ListStore`
(+`Gtk.SingleSelection`/`Gtk.ListView`), пустая позиция —
`Gtk.INVALID_LIST_POSITION`. Ошибочная ссылка на gtk4-обёртку ловится только
на компиляции.

### Выяснено (наследие): MatchRange байтовый, а прыжок — символьный

Offset'ы `MatchRange` из fuzzy/search-движков — **байтовые** (в нижнем регистре
строки, у превью ещё и по escape'd-тексту), а `SourceView.select_and_scroll`
ждёт **символьные** колонки (`get_iter_at_line_offset`). На ASCII совпадает,
на UTF-8 прыжок неточен — известный open follow-up всего семейства
(чинить одним конвертером байт↔символ в `SearchResult`, не по движкам);
новый `@`-движокнамеренно оставлен в той же семантике, чтобы не разъезжалось
с breadrumb-`goto`.
