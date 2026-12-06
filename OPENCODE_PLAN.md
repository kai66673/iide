# План: инструментальная панель OpenCode в iide

Цель — нативная AI-панель в доке iide: виртуальный список айтемов чата
(GtkListView) + поле промпта, поверх HTTP API `opencode serve` (v2).
Стратегия поэтапная: быстрый TUI-хостинг (A) → сервисный слой + действия (C) →
полноценный нативный чат (B). Нативный UI — основной результат.

Ветка: `feature-opencode`.

## Проверенные факты (opencode v2.4.5, экспресс-проверки curl)

- **Запуск сервера**: `opencode serve --port 0` → в stdout строки
  `server listening on http://127.0.0.1:<порт>` и `server password <сгенерированный>`.
  Порт автовыбираемый, адрес только 127.0.0.1.
- **Auth**: HTTP Basic. Валиден вариант «любой непустой username + пароль»
  (например `opencode:<пароль>`). Пустой username — 401.
  Пароль можно задать самому через env `OPENCODE_SERVER_PASSWORD` (тогда
  парсить stdout для пароля не нужно, URL всё равно парсим из stdout).
- **Location-scoped API**: сервер привязан к cwd процесса
  (`"location":{"directory":...}` в ответах) → спавн с `cwd = корень проекта`.
- **Сессии/промпт**:
  - `POST /api/session` с `{}` → `{"data":{"id":"ses_...", "projectID":..., "cost":..., "tokens":...}}`
  - `POST /api/session/{sid}/prompt` телом **`{"text":"..."}`**
    (старый v1-формат `{"parts":[...]}` больше НЕ принимается:
    `InvalidRequestError: Missing key at ["text"]`).
  - Ответ prompt — user-сообщение `msg_...` с `"delivery":"steer"`.
- **События**: `GET /api/event` — SSE:
  - первый кадр `type:"server.connected"` c `data.stream` (ID стрима);
  - кадры `data: {json}`, комментарим-строки `: heartbeat` между ними;
  - типы: `session.execution.started/succeeded`, `session.text.delta`,
    `session.usage.updated`, `session.tool.*`, `permission.asked`, и т.д.;
  - durable-события несут `durable:{aggregateID, seq, version}` — основа для
    ресинхронизации после обрыва;
  - есть массовые « bootstrap»-события при подключении
    (`integration.updated`, `provider.updated`, `model.updated`, ...).
- **Прочее**: `GET /api/model` пуст без настроенных провайдеров — селектор
  моделей берём из сервера; `GET /api/agent` отдаёт агентов (build и т.д.);
  `GET /api/info` — version/pid/urls.
- **Общий фоновый сервис (проверено 06.12.2026, прежний вывод был неверен)**:
  он регистрируется в `$XDG_STATE_HOME/opencode/service.json` —
  `{"id","version","url","pid","password"}`, пароль там открытый (файл
  пользовательский). Basic-auth с ним валиден сразу (curl, v2.4.5:
  `opencode:<password>` → `/api/info` ок, пустой username — 401).
  В iide общий сервис — режим по умолчанию (`opencode-server-mode=shared`),
  выделенный `serve` оставлен опцией (`dedicated`).

## Живой прогон curl (v2.4.5, промпт через strata-стрим, 05.12.2026)

- Полный раунд-трип подтверждён: prompt → `session.inbox.enqueued` →
  `session.execution.started` → `session.reasoning.started/delta/ended` →
  `session.text.started/delta/ended` → `session.step.started/first-token/
  streamed/ended` → `session.execution.succeeded`.
- Дельта в `session.text.delta`/`session.reasoning.delta` лежит в поле
  **`delta`** (не `text`) — ChatModel накрывает своим lenient-бором.
- `session.usage.updated`: `{cost:<num>, tokens:{input,output,reasoning,
  cache:{read,write}}}` — поля совпали с реализацией, но значения
  **кумулятивны по сессии**, и событие прилетает несколько раз за обмен,
  в т.ч. посреди шага со частичными числами (стенд: 502 → 6015 → 6645 за
  prompt+compact). Размером контекстного окна оно быть не может — из него
  вырастало «1500%» (накопленный по шагам `cache.read`). Окно = токены
  `session.step.ended` (один шаг, не накопительные: `input+cache.read+reasoning`).
- Есть ненаблюдаемые в ChatModel типы: `session.step.*`, `session.inbox.*`,
  `session.renamed` (уходят в debug-лог) — на них можно позже перевести
  индикатор «first-token».
- **Bootstrap-кластер (`project.updated`, `agent.updated`, ...) при подключении
  SSE приходит не всегда** — повторное подключение к уже отвечавшему серверу
  даёт только `server.connected`. Значит `projectID` нельзя ждать от события:
  основной фильтр истории — `location.directory == корень проекта`, а
  `project_id` подхватывается опционально (событие или ответ create_session).
- `session.tool.*` в прогоне не попадались (пинг без инструментов) — имена полей
  call-id по-прежнему догадка (`callID|callId|toolCallID|id`).
- Replay `GET /api/session/{sid}/message`: assistant-сообщение с `content`
  списком частей `type:"reasoning"|"text"` (у reasoning есть `time`), user —
  `{text}`; у ассистента также `agent`, `model`, `finish`, `cost`, `tokens`.
- **`GET /api/model` пуст и при глобально настроенном провайдере** (проверено
  в проектной папке) — селектор моделей из этого эндпоинта бесполезен, дефолт
  берётся из глобального конфига opencode.
- **`GET /api/session` отдаёт сессии глобально** (не только своего location) —
  история сессий в UI требует фильтрации по `projectID`/`location`.
- При занятом однослотовом локальном инференсе исполнение может «висеть»
  десятки секунд без терминального события — не считается ошибкой клиента.
- **Компакция (стенд 05.12, `POST /api/session/{sid}/compact` → 200; и как
  slash-команда `/compact`):**
  - события: `session.compaction.started` `{sessionID,reason("auto"|"manual"),inputID}`,
    затем стриминг свода `session.compaction.delta` `{sessionID,text}` (единичными
    кусками, ~160 шт.), финал `session.compaction.ended` `{sessionID,reason,model,
    text(весь свод),tokens,cost}`; при неудаче — `session.compaction.failed`
    `{sessionID,reason,error}`;
  - компакция — **отдельное исполнение**: сервер шлёт на неё свои
    `session.execution.started/succeeded`, но своих `step.ended`/`text.*` у неё нет
    (`text.delta` в потоке были только от обычного обмена);
  - `tokens` в `ended` — расход запроса самой компакции: `input+cache.read`
    ≈ объём контекста **до** сжатия (стенд: «до» 8105 при окне шага 7326);
    настоящее окно **после** узнаём только из `step.ended` следующего шага модели;
  - в истории после сжатия появляется сообщение `type:"compaction"` с `tokens` —
    парсер истории корректно пропускает неизвестные типы;
  - auto-компакция при 14.6k/262k не срабатывала (порог близок к лимиту);
    «1500%» в UI к компакции отношения не имели — причина в кумулятивном
    `session.usage.updated` (см. выше).
- **AUTO-компакция существует и включена по умолчанию (стенд 05.12 + разбор
  бинаря v2.4.5):** дефолты конфига `compaction: {auto: true, keep: 15000,
  background: true}` (у пользователя в глобальном конфиге стоит `{auto: true,
  buffer: 13672}`). Срабатывает при приближении окна к `limit.context − buffer`
  (стенд: limit 12000 + buffer 1500 → compact стартовал сам на втором обмене:
  `session.compaction.started {reason:"auto"}` — у auto-версии поля `inputID`
  нет). Порог берётся из лимита модели (`maxTokens(limit − inputTokens)` в
  коде; для моделей с нативной компакцией провайдера (Anthropic) сервер может
  делегировать — в событии/истории тогда фигурирует `native`). Есть и
  фоновый precompute сводки до переполнения. Для тонкой настройки окна в
  будущем пригодится `GET /api/session/{sid}/context` (возвращает
  `Session.Message.Info[]` — фактически содержимое текущего контекста).

## Архитектура

### Слой сервисов — `src/Services/OpenCode/` (новые файлы)

| Класс | Ответственность |
|---|---|
| `OpenCodeServer` | Жизненный цикл `opencode serve`: поиск бинаря (`find_program_in_path` + override из GSchema — у пользователя opencode живёт в mise); спавн `serve --port 0` через `SubprocessLauncher` (cwd=проект, env `OPENCODE_SERVER_PASSWORD=<random>`); парсинг URL из stdout-пайпа; health-check `GET /api/info`; SIGTERM при закрытии окна; авторестарт с backoff. Паттерны спавна/стримов — как `Services/JsonRpc/RpcProcess.vala` |
| `OpenCodeClient` | libsoup3-обёртка REST: info, create/list/get session, prompt, interrupt, models/agents, permission reply. Весь JSON только здесь (Experimental API → lenient-парсинг, неизвестные поля пропускаем) |
| `OpenCodeEventStream` | Долгоживущий `GET /api/event`: потоковый SoupMessage, парсинг `data:`, heartbeat-таймауты, автопереподключение, типизированные сигналы |
| `OpenCodeChatModel` | `Gio.ListStore` запечатанных айтемов: `UserItem`, `AssistantTextItem` (стриминг delta-буфера), `ReasoningItem`, `ToolCallItem` (машина состояний input-streaming→running→success/failed), `PermissionItem`, `StatusItem`, `UsageItem`. Заполнение из SSE + replay истории через `GET /api/session/{sid}/message` |

Регистрация сервиса: свойство `opencode_service` в `WindowSession`
(по образцу `dap_service`).

### Слой UI — `src/Widgets/Panels/OpenCode/` (новые файлы)

- `OpenCodePanel : BasePanel` — initial_pos = `Panel.Area.END`,
  `panel_id()` = `"OpenCodePanel"`; добавить в массив панелей
  `window.vala` (~строка 558–569)
- `ChatView` — `GtkListView` + `GtkSignalListItemFactory`, разные шаблоны
  айтемов (бабл юзера; текст ассистента selectable-label → позже markdown;
  reasoning collapsible; tool-call expander с input/output и статусом;
  permission-айтем с кнопками once/always/reject; разделители шагов).
  Стриминг — `items_changed` по одному айтему, без полной ревалидации
- `PromptInput` — GtkSourceView; Enter=отправить, Shift+Enter=newline;
  кнопка interrupt; чекбоксы «приложить активный файл/выделение»
  (`Prompt.FileAttachment` в схеме); комбобоксы модели/агента
- Сессии: toolbar «новая сессия» + popover истории (`GET /api/session`,
  фильтр по `location.directory`/projectID — отдаётся глобальный список!);
  текущую сессию храним в `.iide/opencode.json` (не в workspace.json)

### Инфраструктура

- `src/meson.build`: `dependency('soup-3.0')` (в системе 3.8.1 + Vala-vapi есть)
  + новые файлы в `iide_sources`
- GSchema (`data/`): `opencode-enabled`, `opencode-binary-path`,
  `opencode-auto-start` + секция в `PreferencesDialog`
- Экшены через `AppActionsManager`: открыть панель, новый чат,
  «объяснить/рефакторинг выделение»

## Фазы

1. **M1 (M)** — `OpenCodeServer` + `OpenCodeClient` + `OpenCodeEventStream` +
   панель «пузырьки + ввод»: уже полноценно пользуемся
2. **M2 (M)** — полный набор айтемов (tool-calls, reasoning, permissions,
   usage), replay истории, переключение/история сессий, селектор модели/агента
3. **M3 (M+)** — IDE-интеграции: клик по tool-call → открыть файл в редакторе;
   `GET /api/session/{sid}/diff` → diff-просмотр; контекстные экшены
   «Объяснить/Рефакторинг выделение»; «Исправить диагностику» через
   `DiagnosticsService`
4. **В любое время (полдня)** — fallback-вкладка TUI в VTE: по образцу
   `Widgets/ToolViews/TerminalView.vala`, но спавнит
   `opencode --server <URL нашего сервера>` (общий сервер с нативной панелью)

## Риски

- **Experimental API** — схема менялась между минорками (в OpenAPI даже имена
  вида `Event.VersionEncoded_<hash>`): вся десериализация в `OpenCodeClient`,
  lenient-парсинг, пиннинг dev-версии 2.4.5, smoke-тест `/api/info`
- **Обрыв SSE** — events имеют `durable.seq`: replay поseq-ам после
  переподключения (механику уточнить в M1)
- **Многооконность** — в shared-режиме все окна iide (и TUI/CLI) делят один
  общий сервис; в dedicated — один `serve` на окно/проект

## OpenAPI: точные контракты (serve отдаёт /openapi.json, 2.4.5: 166 путей, 593 схемы)

- Схемы событий названы именем типа (`session.tool.called` и т.п., всего 58).
- Tool-события, id вызова = `data.id`, имя только в `input.started` (`data.name`):
  `input.started{name}` → `input.delta{delta}` → `input.ended{text}` →
  `called{input,executed}` → `progress{metadata}` → `success{content[],metadata}` /
  `failed{error{type,message,status},content[]}`. Живой прогон подтвердил цепочку.
- ToolState в истории сообщений: `status: streaming|running|completed|error`
  + `input` — `completed` нормализуем в `success`.
- Permission: событие `permission.asked{sessionID,id,action,resources[],save[],metadata,source,message}`;
  ответ — `POST /api/session/{sid}/permission/{requestID}/reply {"decision":once|always|reject, message?}`;
  незакрытые — `GET /api/session/{sid}/permission`. В live-прогоне build-агент
  разрешение не спросил (external read разрешён политикой) — REST-формы из OpenAPI.
- **Permission вживую (05.12.2026, панель + curl, `permission.asked` подтверждён):**
  - конфиг `"permission": {"bash": {"*": "ask"}}` принимается — это PermissionV1-форма,
    сервер нормализует в v2-правила `{action:"shell",resource:"*",effect:"ask"}`
    (алиасы инструментов: `bash→shell`, `task→subagent`, `apply_patch→patch`);
  - правила резолвятся **на старте исполнения**, не при создании сессии; но
    исполняющийся `serve` конфиг не перечитывает (горячей перезагрузки нет) —
    после правки конфига нужен новый сервер/новое исполнение на нём;
  - незакрытый permission живёт **только в памяти сервера**: после рестарта `serve`
    pending пропадает, tool в истории становится `status:"error"`, карточка неоткуда восстановить;
  - живая форма: `{id,sessionID,action,resources[],save[],source{type,messageID,id}}` —
    у shell-ask поля `message`/`metadata` нет (парсер панели переносит корректно);
  - решения: `once` — tool выполняется, карточка гаснет; `always` — сохраняет
    паттерн из `save` (`echo *`), последующие совпадения идут без спроса;
    `reject` — tool `error{type:"aborted","The user declined this tool call"}` и
    **весь обмен прерывается** (`finish:"error"`, финальный текст не генерируется) —
    в отличие от отказа формы `question`, где исполнение продолжается.
- Prompt body не только `text`: идемпотентный `id` (ретраи безопасны), `files`
  (`PromptInput.FileAttachment` — готовая почва для M3 «приложить файл»),
  `agents`, `skills`, `metadata`, `delivery`, `resume`.
- Риск «Experimental API» сильно смягчается: схема лежит прямо на сервере.

## Чек-лист файлов

- [x] `src/Services/OpenCode/OpenCodeServer.vala` (новый)
- [x] `src/Services/OpenCode/OpenCodeClient.vala` (новый)
- [x] `src/Services/OpenCode/OpenCodeEventStream.vala` (новый)
- [x] `src/Services/OpenCode/OpenCodeChatModel.vala` (новый)
- [x] `src/Services/OpenCode/OpenCodeService.vala` (фасад, вне первоначального плана)
- [x] `src/Widgets/Panels/OpenCode/OpenCodePanel.vala` (новый)
- [x] `src/Widgets/Panels/OpenCode/OpenCodeChatView.vala` (новый)
- [x] `src/Widgets/Panels/OpenCode/OpenCodePromptInput.vala` (новый)
- [x] `src/Services/WindowSession.vala` — поле `opencode_service`
- [x] `src/window.vala` — панель в список + `reveal_opencode_panel()`
- [x] `src/meson.build` — libsoup-3.0 + новые файлы
- [x] `data/*.gschema.xml` — новые ключи + `SettingsService`
- [x] `PreferencesDialog` — страница OpenCode (вкл/автостарт/путь к бинарю)
- [x] Экшены: `show-opencode-panel`, `opencode-new-chat` (без дефолтных клавиш)
- [x] Состояние сессии: `.iide/opencode.json` (отдельный файл, не workspace.json), запись при смене сессии
- [x] Сессии: popover истории (фильтр location.directory/projectID), replay через `GET /api/session/{sid}/message` (сортировка по time.created)
- [x] Tool-calls: точные контракты из OpenAPI + live-прогон; input-стримминг (input_text), состояния, детали в expander
- [x] Permissions: `permission.asked` → айтем с кнопками once/always/reject, `reply` REST, восстановление незакрытых через `GET .../permission`
- [x] Permissions: живой прогон once/always/reject (05.12) + фикс входа в ожидающую сессию: `switch_session` раньше отказывал по `running_session_id`, из-за чего сессию, висящую на permission/форме, было невозможно открыть (deadlock); теперь при незакрытых `GET .../permission`/`.../form` вход разрешён, состояние BUSY ставится/снимается по просматриваемой сессии, `restore_pending_permissions` шлёт `notify_attention` и защищён guard'ом по `current_session_id`
- [x] Markdown-рендер ответов без внешних зависимостей (`OpenCodeMarkdown.vala`: блоки H1–H4/код/правило + инлайн bold/italic/code/strike → Pango markup с защитой code-спанов плейсхолдерами)
- [x] ChatView: паттерн GNOME Console (bind один раз на слот + `content_changed` per-item) — пустые строки при стриминге больше нет, виртуализация подтверждена ригом (~205 связанных виджетов при n=5000)
- [x] Вывод инструментов: декодированный JSON аргументов/вывода (`state.input`, `state.content[]`) с настоящими переводами строк, без внутреннего скролла
- [x] Название сессии: `session.renamed` + `GET /api/session/{sid}` → label в шапке, «✓» в попапе истории
- [x] Попап истории: шире (360px), группы «сессии проекта» / «Другие проекты [каталог]», время в мс, tooltip со стоимостью
- [x] Статистика контекстного окна: окно = токены **последнего шага модели**
  (`input+cache.read+reasoning`); живой источник — `session.step.ended` (кэш
  замеров по сессиям `live_window`, применяется и при переключении сессий),
  REST-оценка — `tokens` последнего assistant-сообщения (сумма по его шагам —
  завышает, только fallback); `session.usage.updated` и `Session.Info.tokens`
  кумулятивны — идут в «всего за сессию» (присваиванием, не `+=`), в окно их
  брать нельзя (могли рождать «1500%»); лимит из резолвнутого конфига (`/api/config`
  → `info.providers[pid].models[mid].limit.context`, fallback —
  `info.model{providerID,model}`), мини-прогресс + «использовано/лимит
  (%, доступно)» + всего за сессию и стоимость; статистика пересчитывается
  и при `switch_session` (раньше строка оставалась с цифрами прежней сессии)
- [x] Компакция: `session.compaction.started/ended/failed` → заметка «🗜» в чате +
  INFO в лог («Компакция: начало/завершена/ошибка», с объёмом контекста до);
  при старте/завершении сбрасывается живой замер окна, после `ended` — обновление
  статистики; `session.compaction.delta` игнорируется в ChatModel (не спамит
  debug-лог и не рисует лишних бабблов); `/compact` → `POST .../compact` уже был
- [x] Компакция v2 (по живому разбору): парсер истории выдаёт part `role:"compaction"`
  (форма: `{type:"compaction", reason, status, summary(<свод!не text>), model, tokens,
  cost, metadata}`; `/message` не упорядочен — сортировка по времени уже есть);
  replay рисует «🗜 Здесь сервер сжал контекст (вручную/авто) (до: ~N токенов)»;
  окно после сжатия = база-минимум (минимальный `input+cache.read` по частям —
  системный промпт+инструменты) + `tokens.output` маркера, клипается значением до
  compact; в реальной сессии сошлось: 77503+2934=80437 при 116523 до (огромный
  базовый промпт компакция не ужимает — это правда, а не баг);
  `session.execution.*` служит страховкой на потерю `compaction.ended` в SSE
- [x] Вход в сессию с идущей компакцией разрешён (третий случай наряду с
  permission/form: закрывать нечего, смотреть не запрещено; компакция на больших
  сессиях длится минутами — блокировка была бы заметна); фоновая компакция,
  завершившаяся без наблюдателя, встречается заметкой при входе в сессию
- [x] Режимы (Build/Plan): `GET /api/agent` (primary && !hidden), `POST /api/session/{sid}/agent`, `agent` при создании сессии, синхронизация из `session.agent.selected`
- [x] Slash-команды: встроенные `/rename` (PATCH title), `/undo` (revert stage+commit), `/compact`, `/session` (список в чат), `/new`, `/help` + серверные (`GET /api/command`, `POST .../command`) c автодополнением в поле ввода
- [x] `request_json`: 2xx без тела (204 No Content у `PATCH /api/session/{sid}`, `POST .../agent`) больше не считается ошибкой
- [x] Вопросы модели (инструмент `question` = v2 «form»): `form.created`/`form.replied`/`form.cancelled`, карточка с вариантами ответа + свой вариант + «Ответить»/«Отклонить» (POST `/form/{fid}/reply` → 204, DELETE `/form/{fid}?message=`), восстановление незакрытых через `GET /api/session/{sid}/form`, подсказка в статусе «ждёт твой ответ» — иначе сессия висит занятой навечно
- [x] CSS панели переведён на валидный для GTK4 синтаксис (`alpha(@x, 0.3)` **без пробела** перед скобкой), убраны двойные `set_parent` у popover'ов MenuButton (2 Gtk-CRITICAL `gtk_widget_set_parent`)
- [x] Статус сессии: `session.execution.started/succeeded/failed/interrupted` привязаны к сессии из события (`running_session_id`); BUSY больше не блокирует переключение сессий (отказ только для той сессии, где прямо сейчас идёт обмен), прерывание идёт в выполняемую сессию; переходы пишутся в лог (`Состояние: A → B`) — иначе вслепую не диагностируется
### UI-вёрстка v3 (06.12, раунд по замечаниям юзера)
- [x] Шапка: текстовый статус «OpenCode: подключён» убран; вместо него
  индикатор-кнопка: спиннер при выполнении (клик — прерывание с подтверждением
  `Adw.MessageDialog`), галочка в готовности, warning при ожидании ответа
  пользователя (form/permission) + warning-цвет названия сессии, крест при
  ошибке; OFF — network-offline. Название сессии акцентировано (bold) и
  красится по состоянию (busy → accent). Индикатор собран из Spinner+Image в
  обычной кнопке: `Gtk.SpinnerButton` отсутствует в vapi Vala 0.56
- [x] Кнопка «Отправить» убрана из отдельной нижней строки; в поле ввода —
  глиф `mail-send-symbolic` (flat+suggested) в одной строке с TextView (frame);
  прерывание: Esc в поле (без подтверждения) или спиннер шапки (с подтверждением)
- [x] Строка статистики контекста переехала в самый низ панели
- [x] Попап истории: удаление сессии корзиной с подтверждением
  (`DELETE /api/session/{sid}` → 204); занятую сессию сервис не даёт удалить;
  удаление текущей → новая сессия; попап пересобирается после удаления
- [x] Thinking-карточка в стиле TUI: айтем `ChatReasoningItem` вместо
  reasoning-баббла; заголовок `Thinking…`+спиннер (раскрыта, пока идёт) /
  `Thought N.Ns` (свёрнута по умолчанию); длительность live — monotonic clock,
  в истории — из `part.time{start|created,end|completed}` (lenient-разбор)
- [x] vapi-gotчуки этого раунда: `Adw.ResponseAppearance` (не `MessageDialog*`
  в имени enum), `new Gtk.Expander (label)` — аргумент обязателен (null ок),
  `Gtk.SpinnerButton` — нет в vapi 0.56

### UI-мелочёвка v3.1 (06.12, по замечаниям юзера к v3)
- [x] Удаление активной сессии не сдвигает кнопки шапки: title-label больше
  не прячется — при пустом заголовке placeholder «новый диалог» (dim-label)
- [x] Прерывание закрывает BUSY детерминированно: после успешного POST
  `/interrupt` сервис сам снимает running/BUSY, не дожидаясь SSE
  (`execution.interrupted` по поведению сервера не гарантирован; `set_state`
  идемпотентен — гонка события и POST безвредна). NOTE: лог юзера показывал
  мгновенный переход сервисного состояния при прерывании — визуальная задержка
  осталась необъяснённой, добавлена DEBUG-строка «Шапка: перерисовка…» для
  окончательной диагностики следующим прогоном
- [x] Незакрытая Thinking-карточка: при терминале исполнения (старт/финиш/
  прерывание) сворачиваем незакрытый reasoning с monotonic-длительностью —
  иначе после обрыва «Thinking…» со спиннером висит вечно (лечит и legacy:
  на следующем execution.started тоже сворачивается)
- [x] Косвенное подтверждение удаления сессий из попапа: тестовая сессия
  «UI v3 (удалишь сам)» исчезла из списка сервера после прогона юзером
- [x] Автоскролл в конец истории при смене сессии и при открытии проекта:
  модель шлёт `history_replaced` после `replay()`; вьюха включает
  follow_bottom и принудительно прокручивает. Одиночный Idle не работает при
  старте (adjustment нулевой до первой раскладки) — `force_bottom()` крутит
  попытки по 120мс, выходя при реальном page_size (скролл в низ), уходе
  пользователя от низа или 40 попытках. Streaming-follow (60px) не тронут
- [ ] (опция) fallback-TUI вкладка

## M3: общий фоновый сервис (06.12.2026)

Цель — сессии iide и TUI/CLI становятся общими: iide подключается к тому же
фоновому сервису, к которому подключается TUI (не поднимает свой `serve`).

### Проверенные факты shared-режима (curl + harness, v2.4.5)

- Регистрация общего сервиса: `$XDG_STATE_HOME/opencode/service.json` =
  `{id, version, url, pid, password}`; Basic-auth паролем из файла работает.
- `GET /api/session` поддерживает серверные фильтры `?directory=`/`?project=`
  (пока используем глобальный список + пометку in_project, как в dedicated).
- `POST /api/session` принимает `location.directory` в теле (в dedicated cwd
  сервера = проект, там location не шлём).
- SSE `GET /api/event` на shared-сервере глобален (все location'ы): кадры несут
  `location` и `data.sessionID` — фильтрация ChatModel по sessionID достаточна.
- Проживание регистрации после kill сервиса: файл остаётся stale — лечится
  проверкой pid + health-check'ом, перезапуск «opencode service start».
- **Build-кворк:** у ninja-цели `data/gschemas.compiled` нет отслеживаемых
  входов (gnome.compile_schemas подаёт директорию) — после правки gschema XML
  пересобирать вручную: `cd build && glib-compile-schemas --targetdir data ../data`.
  Синтаксис enum-choices в схеме: `<choice value="shared"/>` (атрибут value!).

### Реализовано (M3.1 + M3.2)

- [x] Интерфейс `OpenCodeEndpointProvider` (base_url/password/status + сигналы
      url_detected/status_changed/endpoint_lost/start_error; свойства с
      `protected set` — Валa не принимает `private set` у реализации
      интерфейсного read-only, сигналы в классе не дублируем — наследуются)
- [x] `OpenCodeDiscovery` (новый файл): чтение регистрации; валидация pid
      (`/proc/<pid>`) + `GET /api/info` общим клиентом; при отсутствии/
      неживости — `opencode service start` (фолбэк `serve --service` detached)
      и поллинг регистрации до 20 c; FileMonitor на КАТАЛОГЕ регистрации
      (атомарная перезапись файла монитор файла не переживает) + дебаунс-ресинк
      при смене id/url/пароля; таймер живучести pid 10 c; stop() = «отключиться»,
      чужой процесс не убиваем. `OpenCodeServerStatus` и `OpenCodeBinary.find`
      переехали в этот файл (OpenCodeServer тянет WindowSession — изолированно
      не скомпилировать)
- [x] `OpenCodeServer`: реализует провайдер-контракт, `process_exited` →
      `endpoint_lost`, поиск бинаря — общий `OpenCodeBinary.find`
- [x] `OpenCodeService`: два поставщика (server + discovery), режим из
      `opencode-server-mode`, переключение режима на лету в ensure_running
      (обрыв старого поставщика + rewire); verify_health с привязкой к
      поставщику (гонка смены режима игнорируется); stop/shutdown гасят оба
- [x] `OpenCodeClient`: `server_version` из `/api/info`; `create_session`
      с `location.directory` (в shared передаём корень проекта)
- [x] GSchema `opencode-server-mode` (shared|dedicated, default shared) +
      SettingsService + ComboRow в Preferences
- [x] Живой harness (одиночный запуск, вне main-приложения): discovery→READY,
      глобальный список сессий (TUI-сессия «mc» видна), создание сессии с
      location, SSE-события до `session.execution.succeeded`, удаление — ок
- [x] Синхронизация режима извне: TUI-переключатель Plan|Build живёт у TUI
      в клиенте до исполнения — POST `/agent` не шлёт, `session.agent.selected`
      (единственный ивент режима) генерирует только сам POST. До next prompt
      сессия реально не переключена (GET /api/session/{sid} → agent прежний).
      Фикс — сверка на `execution.started`: `OpenCodeClient.get_session()`
      (новый, парсер Session.Info вынесен из list_sessions) + `refresh_session_agent`
      в сервисе: молча приводим current_agent к авторитетному session.agent.
      Проверено: у живой TUI-сессии agent меняется plan→build без наших POST
- [x] Внешние user-сообщения (TUI/CLI) появляются в чате iide: сервер шлёт
      `session.inbox.enqueued {sessionID, inboxID, item.user.payload.text}` —
      у него есть текст (в отличие от delivery-событий). ChatModel: `user_msg_ids`
      + обработчик enqueued. Свои промпты теперь шлют идемпотентный `id` в теле
      POST prompt (сервер принимает клиентский id и создаёт сообщение с ним же,
      в эхе inboxID == он — проверено curl и harness) → своё эхо подавляется,
      чужое показывается пузырком. Harness-прогон: СВОЁ подавлено, внешний id
      помечен «показывается». NOTE: внешний промпт, прилетевший во время
      стриминга, встаёт под текущий стримящийся текст ассистента (steer-семантика)
- [x] **ПАГИНАЦИЯ ИСТОРИИ (найдено живым тестом 06.12)**: `GET /api/session/{sid}/message`
      по умолчанию отдаёт **50 сообщений** (предел `limit` — 200), страница идёт
      «новые первыми», за старыми — `cursor.previous` (без `order`). Без обхода
      страниц длинная сессия в чате обрезалась до последних ~50 сообщений
      (проверка: история mc = 200+ сообщений, iide грузило 95 частей вместо 398).
      list_messages теперь: limit=200 + обход `cursor.previous` (до 10 страниц),
      дедуп по id сообщения, разворот в хронологию. Проверено: harness
      `--history <sid>` → `parts=401 user=8 хронология=да`; в GUI-логе —
      «История подгружена: частей 398» (было 95)
- [x] **порядок steer-сообщения** (найдено живым тестом 06.12, шаги A/B/C):
      пузырёк добавлялся в момент отправки и разрезал один шаг модели — по дампу
      юзера Thought(N) был ВЫШЕ пузырька, а его же tool-карточки НИЖЕ. По трафику:
      send 06:11:39.8, tool.success 06:11:47.07, `step.ended` 06:11:47.074 →
      `inbox.delivered` 06:11:47.081 (модель увидела сообщение на границе шага).
      Реализовано: ChatModel хранит `pending_bubbles` (id → пузырёк, только если
      на момент отправки шло исполнение) и на `session.inbox.delivered`
      переставляет пузырёк в конец списка = на границу доставки (пересборка
      списка через remove_all+append — разовый remove+insert в этой сборке GTK
      bind не перевыпускает, тот же pitfall, что items_changed(pos,1,1)); затем
      `freeze_open_parts()` — открытые части помечаются в `split_parts`, и
      следующая дельта той же пары `(assistantMessageID, ordinal)` продолжает её
      НОВЫМ айтемом ниже пузырька (у text — новый ChatTextItem, у reasoning —
      новая Thinking-карточка, у первой проставляется частичный duration).
      **Позже (06.12) замер по захвату показал, что на v2.4.5 этот путь
      недостижим** — доставка всегда приходится на границу шага, а шаг имеет своё
      `assistantMessageID`; см. пункт «steer: где сервер реально доставляет».
      Код оставлен как страховка
      Карты частей (`text_parts`/`reasoning_parts`) чистятся на ended/terminal
      события и на replay/new_conversation
- [x] **шаг D живого теста (steer во время долгого шага, 06.12 06:50–06:52)**:
      iide (проверено по ps: процесс стартовал в 06:49:48, бинарник 06:42 → в нём
      уже есть M3.5) отправил «В-ТЕСТ-D» в 06:50:58.850 (`inbox.enqueued`,
      `inboxID=msg_0001a24979f40616376e4175`), доставка — только в 06:52:07.792,
      то есть ~69 с ожидание ровно до границы шага (долгий `sleep`), после чего
      сразу `step.started` + reasoning — модель увидела steer следующим шагом
- [x] **компакция сужает историю**: после auto-compaction (`session.compaction.*`,
      окно 212488 → 39258 токенов) `GET /message` отдаёт только сообщения от
      маркера компакции: страниц 2, сообщений 200 (assistant 180, user 11,
      idle 7, synthetic 1, compaction 1). Число частей упало 401 → 382. iide
      компакцию обрабатывает (заметка 🗜 + сброс замера окна), тут расхождений нет
- [x] **пометка внешних сообщений**: пузырёк из `session.inbox.enqueued` (TUI/CLI/
      другое окно) помечается `ChatUserItem.external` → подпись «из другого клиента»
      + приглушённый стиль (`.chat-user-external`); свои промпты — без подписи.
      История (replay) пометку не ставит: REST не различает клиента
- [x] **метка эндпоинта в шапке**: «общий сервис 2.4.5» / «serve <версия>», версия
      из `/api.info`, запасной источник — `version` из `~/.local/state/opencode/service.json`;
      в tooltip — режим и адрес. Скрывается при состоянии OFF
- [x] **permission-карточки для чужих сессий**: проверено кодом — `permission.asked`
      фильтруется только по sessionID (не по клиенту) + восстановление через
      `GET /api/session/{sid}/permission`, кнопки шлют `POST …/permission/{id}/reply`;
      живьем кейс «запрос из TUI» не проверялся
- [x] **наблюдаемость этих веток**: ChatModel раньше не писал ни строчки в
      `iide.log` (обработанные им события не логировались) → по логу случай не
      проверяется. Добавлены DEBUG: «Эхо своего промпта пропущено: <id>»,
      «Внешнее сообщение из inbox: <id>», «Steer: пузырёк <id> перенесён с N на M»,
      «Steer: … часть … закрыта границей доставки / продолжается ниже пузырька»
- [ ] Flatpak: общий сервис из песочницы недоступен (ни файл регистрации, ни
      бинарник хоста) — в flatpak работает только dedicated

## M4: IDE-интеграции (начато 06.12.2026)

### Где брать файл вызова (подтверждено живыми данными, v2.4.5)

- История: `GET /api/session/{sid}/message` → у сообщения массив **`content[]`**
  (не `parts`!), части: `reasoning` / `text` / `tool`. Tool-часть:
  `{type, id, name, state{status, input, content[], metadata}}`.
- Пути: у `read` и `edit` аргумент **`input.path`** — уже абсолютный; у patched-
  вызовов запасной вариант `state.metadata.files[].file` — **относительный**
  (склейка с корнем проекта); у `apply_patch` — маркеры патча
  `*** Update File: <path>` (в этой сессии apply_patch не встречался).
  `shell`/`question`/`subagent` пути не имеют вовсе.
- Live: `session.tool.called` несёт `data.input` объектом (там и `path`), полный
  JSON аргументов — только в `session.tool.input.ended` как **`data.text`
  строкой**; `input.delta` — осколки, для разбора непригодны. В `input_text`
  у айтема лежит разложенный человекомочитаемый текст, поэтому разбор ведётся
  по сырому кадру (`ChatToolItem.details`), а не по `input_text`.
- `read` может указывать на каталог → кнопка только для обычного файла
  (`query_info("standard::type")` == REGULAR).
- Проверка на реальном history этой сессии (181 tool-вызов): путь опознан у 74
  (edit 54/55, read 20/20), shell 104/104 — без пути; все 74 — существующие
  обычные файлы, т.е. кнопка появится у 41% карточек.

### Реализовано

- [x] **M4.1 клик по tool-call → открыть файл**: `ChatToolItem.file_path`
      заполняет `resolve_tool_file()` (сырой кадр: `data.input`/`state.input` →
      `path`/`filePath`/`filename`, затем `metadata.files[].file`, затем
      маркеры патча, затем `data.text` как JSON аргументов); относительные пути
      склеиваются с `WindowSession.get_project_root_path ()`. В карточке
      появляется кнопка «Открыть в редакторе» (`document-open-symbolic`,
      tooltip — абсолютный путь), клик → `OpenCodeChatModel.open_tool_file()` →
      `session.document_manager.open_document ()`. Строку не подсвечиваем:
      `offset` у `read` — это номер строки окна, а не строка правки.
      Разбор вызывается на `tool.called`/`progress`/`input.ended`/`success`/
      `failed` и на replay (`OpenCodeHistoryPart.details`)
- [x] **контракт diff-эндпоинта (проверено живым harness'ом 06.12, v2.4.5)**:
      `GET /api/session/{sid}/diff?from=<id user-сообщения>&to=<id>&context=<N>` →
      `{data:[FileDiff.Info]}` = `{file, patch, additions, deletions, status,
      more?}`; `file` — относительно VCS-корня, `patch` — unified diff
      (`Index:`/`@@`), `context` — строки контекста в ханке (без него — полные
      файлы). Прогон: `harness --diff <sid> <from>` → 9 файлов, +352/−62.
      `from` обязателен по сути: без него сервер берёт ход самого свежего
      user-сообщения и для неактивной сессии отдаёт 0 файлов.
- [x] **diff считается только по VCS**: для сессии с location вне git-репозитория
      (наш тестовый `/home/kai` — не репозиторий) эндпоинт всегда отдаёт пустой
      список, даже если в ходе правились файлы. Поэтому у карточек tool-call
      патч берётся из `metadata.files[].patch` (есть и в live-кадре
      `session.tool.success`, и в истории как `state.metadata`), а не из diff.
      Кнопка в шапке при пустом ответе объясняет причину заметкой.
      Ещё найденный квант: встречается запись `status:"added"` с пустым patch и
      +0/−0 — файл, созданный в ходе и потом удалённый; рендер это переживает
- [x] **M4.2 diff-просмотр**: в чате — карточки `ChatDiffItem` (кнопка ✎ в шапке
      панели, `OpenCodeService.show_turn_diff` → `client.list_diff (from =
      ChatModel.last_user_msg_id, context=5)`): заголовок `файл · +A/−D` со
      статусом, сам unified diff с подсветкой `+`/`-`/`@@`/заголовков
      (css-классы `chat-diff-*`, цвета темы), кнопки «открыть в редакторе»,
      заметка об обрезке (`more`). Плюс **патч каждого вызова прямо в tool-карточке**
      (`ChatToolItem.diff_text/diff_add/diff_del/diff_more` из
      `metadata.files[]`, счётчики считаем по строкам патча — сервер их не даёт)
      и счётчик `+A/−D` в заголовке карточки
- [x] **pitfall раскладки (найдено юзером 06.12, коммит 209b07b)**: у
      `OpenCodeChatView.scroller` `hscrollbar_policy = NEVER`, поэтому
      **минимальная ширина содержимого транслируется вверх** по иерархии.
      Однострочные метки в строках чата (заметка `add_note` → `make_meta_row`,
      `make_note_label`, абсолютный путь и заголовок diff-карточки) делали
      минимум строки равным ширине всего текста: панель переставала сжиматься,
      а чат схлопывался по высоте — карточка «не отображалась», она лежала в
      области нулевой высоты. Лечится `wrap = WORD_CHAR` + `max_width_chars`
      у текста и `ellipsize` у заголовков (у путей diff — `EllipsizeMode.START`,
      чтобы был виден хвост имени). `set_label_widget` у `Gtk.Expander`
      полностью заменяет надпись — в неё кладём всё показываемое (бейдж `+N/−M`
      и путь); `scroller.min_content_width = 200` — нижняя граница, чтобы чат
      не исчезал совсем
- [x] **контракт вложений промпта (проверено curl на живом сервисе 2.4.5, 06.12)**:
      `POST /api/session/{sid}/prompt` принимает `files: [{uri}]`
      (`PromptInput.FileAttachment`, обязательна только `uri`). Для текстового
      файла работает диапазон строк: `file:///path?start=N&end=M` — строки
      **1-базовые и включительные** (`start=10&end=12` вернул ровно
      `sed -n '10,12p'`). Сервер сам читает файл и присылает в `payload.files[]`
      готовый срез (`{uri, name, mime, source, data(base64)}`); в истории
      промпт с вложением занимает **3 части** (текст + файл-часть), т.е. цена
      контекста реальная. Края: `end` за концом файла → усекается (200, не ошибка);
      `start > end` → пустой срез; `start=0&end=0` и урна без query → весь файл;
      `resume:false` → сообщение уходит в inbox и **не появляется** в
      `GET /message` до доставки (`/message` пустой)
- [x] **M4.3 контекстные экшены редактор → чат**: три экшена `AppAction`
      (`application.vala`): `opencode-explain-selection`,
      `opencode-refactor-selection`, `opencode-fix-diagnostics`; пункты добавлены
      в `SourceView.extra_menu` — это **унаследованное свойство `Gtk.TextView`**
      (не GtkSourceView! в gtksourceview-5.vapi его нет, в gtk4.vapi есть), GTK
      подмешивает модель во встроенное контекстное меню вьюхи, экшены ищутся как
      `app.*`. Вызывается `OpenCodeService.ask_about_range (uri, start, end, kind,
      extra, buffer_dirty)` → промпт + `files:[file://…?start=&end=]`;
      выделения нет → спрашиваем строку под курсором; не сохранённый буфер помечается
      в промпте (сервер читает диск). Диапазон у diag-экшена: границы всех диагностик
      ±60 строк, но не шире 400 строк (иначе — весь файл без query).
      `DiagnosticsService.get_server_map()` ключеванный по **серверу**, поэтому
      диагностики файла собираются перебором всех серверов по урне.
      Пузырёк подписывает вложение («📎 foo.vala:10-12»,
      `ChatUserItem.attach`), в чат падает заметка `💬 …`/`🩹 …`
- [x] **две ловушки M4.3 (найдено юзером 06.12, баг «не тот файл уехал в read»)**:
      1) `StringBuilder.printf (fmt, …)` в Vala — это `g_string_printf`, он **заменяет
      содержимое буфера**, а не добавляет. В `append_range_hint` это стирало уже
      набранную первую строку промпта: в модель уходило `"(строка 21): что он делает…"`
      без имени файла (видно по `session.inbox.enqueued` — сервер эхо-ит текст 1:1,
      я проверил A/B-прогонами с тем же текстом/урной: ничего он не переписывает).
      Нужен `append_printf`.
      2) **async-параметр `string[]` живёт по ссылке**: Vala в async-трупампине пишет
      `_data_->file_uris = file_uris` без копии, а вызывающий код освобождает свой
      массив сразу после `.begin()`. В `ask_about_range` это дало use-after-free к
      моменту `client.send_prompt` (он происходит после `yield ensure_running()`):
      вложение уходило пустым, сервер писал `files: []`, фрагмент до модели не доезжал
      вовсе — отсюда и «модель читает не тот файл». Лечится копированием массива в
      первых строках `send_prompt` **до первого await** (первый срез корутины
      выполняется синхронно внутри `.begin()`, массив вызывающего ещё жив).
      Проверка: `session.inbox.enqueued` теперь обязан нести `files:[{name,data}]`.
      В `ask_about_range` добавлен DEBUG-лог: первые 110 символов промпта + урна
      вложения, чтобы это было видно из одного клика.
      Общий вывод на будущее: любой `string[]`-параметр async-метода OpenCode надо
      копировать у получателя, а `.printf` на StringBuilder — только как `g_string_printf`
      (сброс буфера)
- [x] **M4.3 проверен в GUI (юзер, 06.12, бинарь 16:38)**: «Объяснить выделение» из
      контекстного меню редактора доезжает целиком (имя файла в промпте + вложение),
      модель разбирает именно выделенный фрагмент. После фикса `88e411a`
- [x] **fix-diagnostics проверен живьём (юзер, 06.12, Python-проект bcad-ws)**: в
      логе `Диагностики файла для запроса: 2 (file:///…/priority_menu.py)` +
      `Диапазон вложения для диагностик: 1-173`, а в истории сообщения —
      `files=['priority_menu.py']` (т.е. после `88e411a` вложение доезжает).
      Важный побочный факт: модель на этот промпт ушла **сама воспроизводить
      диагностики** — `mkdir -p /tmp/opencode/pm`, `cp` файла, запись
      `pyrightconfig.json`, запуск `basedpyright`. Общий сервис отвечает за
      разрешения по **своим** правилам (настройки iide на него не влияют), так что
      контекстный «исправь диагностику» может породить shell/write за пределами
      проекта — это надо учитывать при выборе политик shared-сервиса
- [x] **steer: где сервер реально доставляет (замер по всему SSE-захвату 06.12, v2.4.5)**:
      41 доставка — 32 сразу после `session.step.ended`, 1 после `session.text.ended`,
      8 в момент `session.execution.started` (первое сообщение прогона). **Посреди
      части доставки не было ни разу**: из 561 `step.ended` ни одного с незакрытой
      частью — сервер всегда закрывает `text.ended`/`reasoning.ended` раньше конца
      шага. И каждый шаг — это **отдельное** `assistantMessageID` (шаг 1
      `…157T0jmLPz`, шаг 2 `…wZDhfdcgcu`), а не одно сообщение на исполнение.
      Следствие: `freeze_open_parts()`/`split_parts` в v2.4.5 **недостижимы** —
      «та же пара (assistantMessageID, ordinal) продолжается ниже пузырька»
      структурно невозможно (юзер не мог воспроизвести разрез, и это не его ошибка:
      то, что он описал как «не режется, а прерывается», и есть корректное
      поведение — часть закрывается на границе шага, продолжение это уже новый шаг).
      Единственный работающий механизм — перенос пузырька на границу, подтверждён
      живьём: `Steer: пузырёк msg_0001a24bb72f… перенесён с 32 на 34` (17:17:08).
      Разрез оставлен страховкой на случай, если сервер начнёт доставлять посреди
      шага; в бинаре 17:14 добавлены положительные отметки («на границе доставки
      открытых частей нет», «пузырёк уже последний (#N), перенос не требуется»),
      чтобы молчание не отличалось от бага — этот бинар ещё не запускался.
      **Подтверждено вторым прогоном (юзер, 17:17, бинарь 17:14):** `Steer: пузырёк
      msg_0001a24bb72f29dcd1f6d509 перенесён с 32 на 34` + `Steer: на границе
      доставки открытых частей нет` — ровно то, что предсказывал замер
- [x] **проверки M4.3 по замечаниям юзера (п.2, 3, 4 — «Ок»)**: пустой список
      диагностик, запрос без выделения (строка под курсором) и несохранённый буфер
      отработали как описано
- [x] **«Рефакторинг выделение» проверен живьём (юзер, 06.12 17:32–17:38, bcad-ws)**:
      `Контекстный экшен: refactor, выделение, строки 27-29` + `Промпт из редактора:
      Предложи рефакторинг… | вложение: …?start=27&end=29`. Правок не было: 11 вызовов
      инструмента, все только чтение (`glob`/`grep`/`read`/`sed`), финал — «скажите
      „принято“ — внесу правку». Модель нашла скрытую связь: то же имя D-Bus-протокола
      лежит вторым местом в `packages/bcad-main/bcad/dbus/dbus_apps_registry.json`
      и потребляется в `bcad-main/bcad/launcher.py:139`; соседний `dbus_object_name()`
      (стр. 31-33) вынесен за приложенный диапазон. Цена прогона: 6 мин, окно шага
      45,7k токенов, 500k накопленных по сессии — весь шлейф осел в активной сессии
      (пункт про новую сессию для контекстного запроса)
- [x] **shared-сервис вещает на ВСЕ проекты — кадры несут `location.directory`**
      (видно по всем захваченным кадрам: `"location":{"directory":"/home/kai"}`).
      Из-за этого `running_session_id` (OpenCodeService) заполнялся `execution.started`
      **любой** сессии сервиса, а `interrupt_current` берёт именно его целью → кнопка
      «Прервать» в iide могла прервать чужое исполнение (моё агентское, TUI, окно
      другого проекта). Подтверждено живьём в refactor-гоне: `Состояние: выполняется →
      подключён (сессия ses_db9734b16ffe…, выполнение ses_db76c2addffer…)` — «выполнение»
      было моей сессией. Реализовано: `OpenCodeEventStream.event` передаёт 4-м параметром
      `location_dir` кадра, `OpenCodeService.own_location()` сверяет его с корнем окна
      (своими считаются и вложенные папки, и родительский каталог; пустая локация — своя),
      чужие `execution.started` в `running_session_id` не пишутся и помечаются в логе
      `Чужая локация на старте исполнения: <путь> (сессия <id>)`
- [x] **порог вложения для контекстных экшенов (решение юзера 06.12: «не прикладывать,
      сослаться в промпте»)**: `MAX_ATTACH_LINES = 600` — выделение длиннее во вложение
      не уходит вовсе, в промпте файл + строки и прямая инструкция «прочитай сам
      (read c offset/limit)», в чате заметка `📎 Фрагмент не приложен (N строк) — модель
      прочитает его сама`, в логе `Контекстный экшен: выделение N строк > 600 — вложение
      не прикладываем` и DEBUG `… | вложение: нет`. У diag-экшена та же логика сверху:
      `MAX_SPAN = 400` → файл целиком, но только если файл ≤ `MAX_WHOLE_FILE_LINES = 900`
      строк, иначе тоже без вложения: `Диапазон вложения для диагностик: без вложения
      (в файле N строк)`
- [x] **подпись вложения восстанавливается при replay (06.12, офлайн-проверка harness
      `--history` по живой истории)**: декодер `list_messages` читает `files[]`
      user-сообщения (`{data:<base64>, mime, name, source:{type:"uri",
      uri:"file:///…?start=N&end=M"}}` — урну с query сервер хранит как есть) и кладёт
      подпись в `OpenCodeHistoryPart.attach`; формат сборки вынесен в общий
      `OpenCodeClient.attach_labels` (им же пользуется живая отправка), `replay`
      прокидывает его в `add_user_message`. Проверка без GUI (bcad-ws-сессия,
      `parts=112 user=12`): `📎 priority_menu.py:1-173`, `📎 admin_main_window.py:27-29`,
      `📎 admin_main_window.py:27-27` — те же подписи, что в живом прогоне; у сообщений
      без вложения — пусто. Вложения без `source.uri` (вставленные в промпт байтами)
      в подписи не показываем: диапазона у них нет
- [x] **утечки между сессиями в shared-режиме (06.12, заявка юзера, разбор по трафику)**:
      1) **карточки вопросов из чужих сессий**. Контракт: `form.created` несёт sessionID
      **внутри `data.form`** (4 из 4 кадров), а все прочие нужные типы — на верхнем уровне
      `data.sessionID` (проверено по всем 88 777 кадрам захвата: 74 835 reasoning.delta,
      6 839 text.delta, 799 tool.called, … — вложенных нет). Старый фильтр ChatModel читал
      только `data.sessionID`, для `form.created` получал null и пропускал карточку.
      Живые случаи утечки: 16:51:20 и 17:47:25 — форма из моей сессии `ses_db76c2addf`,
      iide в это время смотрел `ses_db4da79dff…` и `ses_db9734b16ffe…`, в логе всякий раз
      «Вопрос от модели: ждём ответа пользователя». Реализовано: общий
      `OpenCodeClient.event_sid()` (верх уровня + один уровень обёрток form/permission/info),
      строгая сверка в `ChatModel.handle_event` (пустой `session_id` = своей сессии нет →
      чужое тоже отбрасывается), сервисные `form.*`/`permission.replied` шумят только по
      своей сессии, в логе «Опрос из чужой сессии …» и «Карточка … из чужой сессии … отброшена»
      2) **хвост прежней сессии в новом диалоге**: `ChatModel.new_conversation()` не обнулял
      `session_id`, поэтому при создании новой сессии во время исполнения S1 её текстовые
      и tool-события продолжали приходить в пустой чат. Исправлено: `new_conversation()`
      обнуляет `session_id`, `replay()` переведён на `reset_chat_state()` (историю чистит,
      сессию не отвязывает), плюс отметка «Новый диалог: исполнение <sid> продолжается,
      его события в чат не пойдут»
- [x] **`permission.asked` в shared-потоке не наблюдался**: за 88 777 кадров — ноль
      (54 «упоминания» в логах оказались эхом текста/рассуждений моей сессии). Карточки
      разрешений в iide приходят из `GET /api/session/{sid}/permission`
      (`restore_pending_permissions`). Форма live-события потом подтверждена по бинарнику
      сервера (см. ниже): sessionID там на верхнем уровне, так что строгий фильтр такие
      карточки не режет; при этом событие без sessionID по-прежнему отбрасывается —
      REST-восстановление покрывает случай, а карточка не в той сессии хуже, чем её отсутствие
- [x] **вход в сессию с идущим обменом (решение юзера 06.12: разрешить + починить
      склейку частей; замеры mid-run на v2.4.5, сессии создавались и удалялись)**:
      что отдаёт `GET /message`, пока шаг не закрыт (`time.completed=null`):
      * текст подкладывается по мере стриминга (527 → 1165 символов mid-run, 4794 в итоге)
      * `reasoning` mid-run пустой (0 символов при 569 пришедших дельтах; 187 символов
        только после `reasoning.ended`) — его сервер дописывает по закрытии части
      * незакрытый tool-вызов виден: `state=running`, `time` без `completed`, **`id` есть**
        (`call_f780a…`), и это в точности тот `callID`, что в SSE-событиях
      * у незакрытого сообщения ровно **одна** незакрытая часть — последняя
        (проверено декодером на живых сессиях: `in_flight` = tool/`state=running`, потом
        text/6822 символа; предыдущие части уже закрыты)
      * пустые reasoning-части в истории встречаются часто (модель без размышлений на шаге)
      Контракт частей: живой ключ — пара `(assistantMessageID, ordinal)`, но `ordinal`
      в истории **не отдаётся** (ключи part: `text`/`type`, `native`/`text`/`time`/`type`),
      при этом по всему живому захвату (803 `reasoning.started` + 117 `text.started`)
      у сообщения **не бывает больше одной reasoning- и одной text-части, обе ordinal 0** →
      ключ незакрытой части восстанавливается как `"<msgID>:0"`.
      Реализовано: декодер помечает `in_flight` последнюю часть незакрытого сообщения
      (или добавляет служебную часть `role="open"`, если частей ещё нет), replay
      регистрирует её в `text_parts`/`reasoning_parts`/`tool_items` (adopt_inflight_*),
      живые `.started` той же пары ключей не плодит новый блок, а принимает существующий;
      чат получает спиннер «Выполняется…», `exec_running=true` (steer-пузырьки работают)
      и заметку, что размышления текущей части до момента входа не видны. Отказ входить
      в занявшуюся сессию убран полностью (кроме случаев «ждёт ответа» и компакции — они
      и раньше пропускали). Гонка «обмен закрылся ровно пока читали историю» (событие
      окончилось, когда сессию ещё не смотрели) закрывается перепроверкой истории через
      2,5 с (`settle_inflight_check` → `settle_finished_inflight`) и стартом нового шага
- [x] **форма `permission.asked` подтверждена по коду сервера (строки бинарника
      v2.4.5), живьём не встречалась ни разу**: схема `Permission.Request` =
      `{id, sessionID, action, resources[], save, metadata, source, message}` —
      **sessionID на верхнем уровне `data`**, так что строгий фильтр его не режет;
      `permission.replied` = `{sessionID, requestID, reply:"once"|"always"|"reject"}`.
      Код сервера сверяет так же: `p.data.sessionID===f.sessionID` для permission и
      `p.data.form.sessionID===f.sessionID` для form — это независимое подтверждение
      того, что у form сессия вложена. Пустая карточка разрешения из события невозможна:
      событие без sessionID отбрасывается, а REST-восстановление её дорисует
- [ ] M4.3 хвосты: `AppActionsManager` не зовёт `can_execute()` — пункты меню всегда
      активны, защита только внутри `execute()`
- [ ] M4.3 возможные улучшения (обсуждено с юзером 06.12 — оставили как есть):
      1) **сессия для контекстного запроса**: сейчас запрос уходит в **активную**
      сессию проекта (`send_prompt` → `current_session_id`), т.е. общий контекст
      чата сохраняется, но каждый «объяснить/исправить» раздувает обмен и
      смешивается с обычным чатом. Варианты: новая сессия на каждый запрос
      (`new_conversation()` перед отправкой; возврат — через попап истории) либо
      gsettings-тумблер на странице настроек по умолчанию «новая сессия»
      2) **пер-view группа экшенов вместо `app.*`**: пункты сейчас зовут
      `app.opencode-*`, а экшен берёт `win.get_active_source_view()` = видимый
      child самого свежего фрейма (`window.vala:733`). При двух открытых
      редакторах это теоретически может быть не тот, в котором открыли меню
      (в живом тесте редактор определился верно). Надёжнее — `insert_action_group`
      с группой на самом `SourceView` (образец: `TerminalView.vala:181` +
      `set_enabled` из `selection_changed` там же, :142/:234), плюс пункты серые
      без выделения — заодно закрывает пункт про `can_execute()`
