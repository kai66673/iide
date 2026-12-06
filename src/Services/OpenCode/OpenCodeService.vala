/*
 * Фасад интеграции OpenCode для окна (проекта):
 * сервер процесса, HTTP-клиент, событийный SSE-поток и модель чата.
 * Панель общается только с этим сервисом.
 */

public enum Iide.OpenCodeState {
    OFF,        // сервер не запущен
    STARTING,   // запуск / health-check в процессе
    CONNECTED,  // API доступен, можно слать промпты
    BUSY,       // идёт выполнение сессии
    FAILED      // бинарник не найден или health-check не прошёл
}

public enum Iide.OpenCodeAskKind {
    EXPLAIN,            // «Объяснить выделение»
    REFACTOR,           // «Рефакторинг выделение»
    FIX_DIAGNOSTICS     // «Исправить диагностику» (берём диагностики DiagnosticsService)
}

public class Iide.OpenCodeService : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE";
    private const int START_TIMEOUT_MS = 20000;
    private const string SESSION_FILE_NAME = "opencode.json"; // в каталоге .iide/
    // строки контекста в ханках diff (GET /diff без context — полные файлы)
    private const string DIFF_CONTEXT_LINES = "5";

    private weak WindowSession session;
    private weak LoggerService logger;

    public OpenCodeServer server { get; private set; }
    public OpenCodeDiscovery discovery { get; private set; }
    public OpenCodeClient client { get; private set; }
    public OpenCodeEventStream event_stream { get; private set; }
    public OpenCodeChatModel chat_model { get; private set; }

    // активный поставщик эндпоинта (server или discovery — по opencode-server-mode)
    private OpenCodeEndpointProvider? provider = null;
    private string active_mode = ""; // режим, под который реально переключены подключения

    public string current_session_id { get; private set; default = ""; }

    // Название текущей сессии — генерируется сервером (автозаголовок после
    // первого обмена); отслеживается событием session.renamed и REST
    public string current_session_title { get; private set; default = ""; }

    // ID проекта от сервера (прилетает bootstrap-событием project.updated) —
    // им фильтруем глобальный список сессий; листинг отдаёт и location.directory,
    // это запасной фильтр
    public string project_id { get; private set; default = ""; }

    private bool restored_pending = false; // ждём сервер, чтобы подгрузить историю

    private OpenCodeState _state = OpenCodeState.OFF;
    public OpenCodeState state { get { return _state; } }

    public signal void state_changed (OpenCodeState state);
    public signal void session_title_changed (string title);
    public signal void agents_changed ();
    public signal void context_stats_changed ();
    public signal void commands_changed ();
    // сессия ждёт ответа пользователя (опрос question или разрешение)
    public signal void attention_changed ();

    public bool awaiting_user {
        get {
            return chat_model.count_pending_forms () > 0 ||
                   chat_model.count_pending_permissions () > 0;
        }
    }

    // --- что показать в шапке про эндпоинт (M3: общий сервис vs свой serve) ---

    // true — подключения ведут на общий фоновый сервис (opencode-server-mode=shared)
    public bool shared_endpoint {
        get { return active_mode != "dedicated"; }
    }

    // версия сервера: из последнего health-check (/api.info), для общего
    // сервиса запасной источник — версия из ~/.local/state/opencode/service.json
    public string server_version_display {
        get {
            if (client.server_version != "") {
                return client.server_version;
            }
            return shared_endpoint ? discovery.service_version : "";
        }
    }

    public string server_endpoint_display {
        get { return provider != null ? provider.base_url : ""; }
    }

    private void notify_attention () {
        attention_changed ();
    }

    // режим (агент) — build/plan/...; видимость в UI = mode==primary && !hidden
    public string current_agent { get; private set; default = "build"; }
    public Gee.ArrayList<OpenCodeAgentInfo> agents { get; private set; }

    // статистика контекстного окна: context_used — снимок последнего шага
    // модели (input+cache.read+reasoning из tokens последнего assistant-
    // сообщения); session_tok_total — накопленные токены всех обменов сессии
    public int64 context_used { get; private set; default = 0; }
    public int64 session_tok_total { get; private set; default = 0; }
    public int64 context_limit { get; private set; default = 0; }
    public double session_cost { get; private set; default = 0.0; }
    public int64 tok_input { get; private set; default = 0; }
    public int64 tok_output { get; private set; default = 0; }
    public int64 tok_reasoning { get; private set; default = 0; }
    public int64 tok_cache_read { get; private set; default = 0; }

    // кэш: серверные команды и лимиты контекста моделей
    private Gee.ArrayList<OpenCodeCommandInfo> server_commands;
    private Gee.HashMap<string, int64?> limit_cache;
    // измеренный вживую размер окна контекста по сессиям (sid → tokens
    // последнего шага модели из session.step.ended); компакция его сбрасывает
    private Gee.HashMap<string, int64?> live_window;
    // сессии, где прямо сейчас идёт компакция (guard переключения на них не
    // реагирует: смотреть compacting-сессию можно, закрывать там нечего)
    private Gee.HashSet<string> compacting;
    // компакция завершилась в фоновой сессии — заметку отдаём при входе
    private Gee.HashSet<string> compacted_pending_note;

    public OpenCodeService (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;
        this.agents = new Gee.ArrayList<OpenCodeAgentInfo> ();
        this.server_commands = new Gee.ArrayList<OpenCodeCommandInfo> ();
        this.limit_cache = new Gee.HashMap<string, int64?> ();
        this.live_window = new Gee.HashMap<string, int64?> ();
        this.compacting = new Gee.HashSet<string> ();
        this.compacted_pending_note = new Gee.HashSet<string> ();

        this.server = new OpenCodeServer (session);
        this.client = new OpenCodeClient (logger);
        this.event_stream = new OpenCodeEventStream (client, logger);
        this.chat_model = new OpenCodeChatModel (session);
        this.discovery = new OpenCodeDiscovery (logger, client);

        wire_provider (server);
        wire_provider (discovery);
        wire_service_signals ();
    }

    // оба поставщика эндпоинта (выделенный serve / общий сервис) подключаются
    // одинаково — выбор режима происходит в ensure_running
    private void wire_provider (OpenCodeEndpointProvider p) {
        p.url_detected.connect ((url) => {
            verify_health.begin (url, p);
        });
        p.status_changed.connect ((status) => {
            switch (status) {
            case OpenCodeServerStatus.STARTING:
                set_state (OpenCodeState.STARTING);
                break;
            case OpenCodeServerStatus.READY:
                if (_state != OpenCodeState.BUSY) {
                    set_state (OpenCodeState.CONNECTED);
                }
                break;
            case OpenCodeServerStatus.FAILED:
                set_state (OpenCodeState.FAILED);
                break;
            case OpenCodeServerStatus.STOPPED:
                if (_state != OpenCodeState.FAILED) {
                    set_state (OpenCodeState.OFF);
                }
                break;
            }
        });
        p.endpoint_lost.connect ((code) => {
            event_stream.stop ();
            client.clear_endpoint ();
            compacting.clear ();
            compacted_pending_note.clear ();
            if (_state == OpenCodeState.BUSY) {
                chat_model.add_note (_("Сервер OpenCode завершился"));
            }
        });
        p.start_error.connect ((message) => {
            chat_model.add_note (message);
        });
    }

    // собственная сигнальная обвязка сервисного слоя — один раз из конструктора
    // (event_stream.event, восстановление сессии, ответы форм/разрешений)
    private void wire_service_signals () {
        event_stream.event.connect ((type, data, source, loc_dir) => {
            chat_model.handle_event (type, data, source);
            switch (type) {
            case "project.updated":
                if (data != null && data.has_member ("id") &&
                    data.get_member ("id").get_value_type () == typeof (string)) {
                    var pid = data.get_string_member ("id");
                    if (pid != "" && pid != project_id) {
                        project_id = pid;
                        logger.info (LOG_DOMAIN, "ID проекта от сервера: " + pid);
                    }
                }
                break;
            case "session.renamed":
                // сервер сам переименовал сессию (автозаголовок после обмена)
                if (data != null && current_session_id != "") {
                    var esid = (data.has_member ("sessionID") &&
                                data.get_member ("sessionID").get_value_type () == typeof (string))
                        ? data.get_string_member ("sessionID") : "";
                    var ntitle = (data.has_member ("title") &&
                                  data.get_member ("title").get_value_type () == typeof (string))
                        ? data.get_string_member ("title") : "";
                    if (esid == current_session_id && ntitle != "") {
                        set_session_title (ntitle);
                    }
                }
                break;
            case "session.execution.started":
                // выполнение привязано к сессии из события: BUSY показываем для
                // той сессии, которую смотрим, а «занятость» помним для всех —
                // это нужно и для корректного прерывания, и для переключения.
                // НО: общий сервис вещает события всех проектов и клиентов,
                // поэтому чужие локации (моё агентское исполнение, TUI в другом
                // проекте, окно другого проекта) в running_session_id не пишем —
                // иначе interrupt_current («Прервать» в шапке) пошлёт прерывание
                // в чужую сессию
                var xsid = event_session_id (data);
                if (!own_location (loc_dir)) {
                    logger.debug (LOG_DOMAIN,
                        "Чужая локация на старте исполнения: %s (сессия %s) — занятость не запоминаем".printf (
                            loc_dir, xsid != "" ? xsid : "?"));
                    break;
                }
                running_session_id = xsid != "" ? xsid : current_session_id;
                if (xsid == "" || xsid == current_session_id) {
                    set_state (OpenCodeState.BUSY);
                }
                // TUI-переключение режима (Tab Plan|Build) живёт у TUI в клиенте
                // до исполнения: POST /agent он не шлёт, события нет. На старте
                // исполнения сверяемся с авторитетным session.agent сервера
                refresh_session_agent.begin (
                    xsid != "" ? xsid : current_session_id);
                break;
            case "session.execution.succeeded":
            case "session.execution.failed":
            case "session.execution.interrupted": {
                var xsid = event_session_id (data);
                if (running_session_id != "" && (xsid == "" || xsid == running_session_id)) {
                    running_session_id = "";
                }
                // страховка: событие compaction.ended могло потеряться в SSE —
                // терминальное исполнение закрывает и compacting-флаг, и
                // недонесённую заметку отдаём при входе в сессию
                if (xsid != "" && compacting.contains (xsid)) {
                    compacting.remove (xsid);
                    if (xsid != current_session_id) {
                        compacted_pending_note.add (xsid);
                    }
                }
                bool watching = xsid == "" || xsid == current_session_id;
                if (_state == OpenCodeState.BUSY && (watching || running_session_id == "")) {
                    set_state (OpenCodeState.CONNECTED);
                }
                if (type != "session.execution.succeeded") {
                    notify_attention ();
                }
                break;
            }
            case "form.created": {
                // опросы чужих сессий (моё агентское исполнение, TUI, другой
                // проект) не должны ни шуметь в уведомлениях, ни попадать в чат:
                // карточку отсекает фильтр ChatModel, тут — само уведомление
                var fsid = event_session_id (data);
                if (fsid != "" && fsid != current_session_id) {
                    logger.debug (LOG_DOMAIN, "Опрос из чужой сессии %s (у нас %s) — не показываем".printf (
                        fsid, current_session_id != "" ? current_session_id : "нет сессии"));
                    break;
                }
                logger.info (LOG_DOMAIN, "Вопрос от модели: ждём ответа пользователя");
                notify_attention ();
                break;
            }
            case "form.replied":
            case "form.cancelled":
            case "permission.replied": {
                var fsid = event_session_id (data);
                if (fsid != "" && fsid != current_session_id) {
                    break;
                }
                notify_attention ();
                break;
            }
            case "session.usage.updated":
                update_context_from_usage (data);
                break;
            case "session.step.ended":
                update_window_from_step (data);
                break;
            case "session.agent.selected":
                // агент сменился (в т.ч. извне — TUI/CLI); форма {sessionID,agent}
                if (data != null && data.has_member ("agent") &&
                    data.get_member ("agent").get_value_type () == typeof (string)) {
                    var esid = (data.has_member ("sessionID") &&
                                data.get_member ("sessionID").get_value_type () == typeof (string))
                        ? data.get_string_member ("sessionID") : "";
                    var aid = data.get_string_member ("agent");
                    if (aid != "" && (esid == "" || esid == current_session_id) &&
                        aid != current_agent) {
                        current_agent = aid;
                        agents_changed ();
                    }
                }
                break;
            case "session.compaction.started": {
                // компакция — отдельное исполнение (сервер шлёт на неё свои
                // execution.started/succeeded); замеры старого окна больше
                // не действительны
                var csid = event_session_id (data);
                if (csid != "") {
                    live_window.unset (csid);
                    compacting.add (csid);
                }
                logger.info (LOG_DOMAIN, "Компакция: начало (%s, sid=%s)".printf (
                    compaction_reason (data), csid));
                if (csid == "" || csid == current_session_id) {
                    chat_model.add_note (_("🗜 Сервер сжимает контекст…"));
                }
            }
                break;
            case "session.compaction.ended": {
                var csid = event_session_id (data);
                if (csid != "") {
                    live_window.unset (csid);
                    compacting.remove (csid);
                }
                // tokens в этом событии — расход самой компакции: её вход+кэш
                // примерно равны объёму контекста ДО сжатия
                int64 before = 0;
                var tk = event_object_member (data, "tokens");
                if (tk != null) {
                    before = json_int64 (tk, "input") + json_int64 (tk, "reasoning");
                    var cc = tk.get_member ("cache");
                    if (cc != null && cc.get_node_type () == Json.NodeType.OBJECT) {
                        before += json_int64 (cc.get_object (), "read");
                    }
                }
                logger.info (LOG_DOMAIN, "Компакция: завершена (%s, sid=%s, контекста до: %lld токенов)".printf (
                    compaction_reason (data), csid, before));
                if (csid == "" || csid == current_session_id) {
                    chat_model.add_note (_("🗜 Контекст сжат (%s). Размер окна теперь показан прикидкой и уточнится на следующем шаге модели.").printf (
                        compaction_reason (data)));
                    // после сжатия контекста стало меньше — пересчитываем
                    fetch_context_stats.begin (csid != "" ? csid : current_session_id);
                } else if (csid != "") {
                    logger.info (LOG_DOMAIN, "Компакция завершилась в фоновой сессии (заметку отдаём при входе): %s".printf (csid));
                    compacted_pending_note.add (csid);
                }
            }
                break;
            case "session.compaction.failed": {
                var csid = event_session_id (data);
                if (csid != "") {
                    compacting.remove (csid);
                }
                logger.info (LOG_DOMAIN, "Компакция: ошибка (sid=%s)".printf (csid));
                if (csid == "" || csid == current_session_id) {
                    chat_model.add_note ("⚠ " + _("Компакция контекста не удалась"));
                }
            }
                break;
            }
        });

        load_persisted_session ();

        chat_model.permission_reply_requested.connect ((request_id, decision) => {
            reply_permission.begin (request_id, decision);
        });

        // ответы на вопросы (form.created от инструмента question) — в REST
        chat_model.form_reply_requested.connect ((fid, answer_json) => {
            send_form_answer.begin (fid, answer_json);
        });
        chat_model.form_cancel_requested.connect ((fid) => {
            cancel_form_request.begin (fid);
        });
    }

    // M4.2: изменения последнего хода сессии — GET /api/session/{sid}/diff.
    // Считается по VCS: если каталог сессии не в git-репозитории, сервер
    // отдаёт пустой список (проверено на сессии в /home/kai без git)
    public async void show_turn_diff () {
        if (current_session_id == "" || !client.has_endpoint) {
            chat_model.add_note (_("🗕 Diff недоступен: нет активной сессии"));
            return;
        }
        var from = chat_model.last_user_msg_id;
        var diffs = yield client.list_diff (current_session_id, from, null, DIFF_CONTEXT_LINES);
        logger.info (LOG_DOMAIN, "Diff: запрошен ход (from=%s), файлов %d".printf (
            from != "" ? from : "<автоматически>", diffs.size));
        chat_model.show_diff (diffs, _("🗕 Изменения хода сессии"));
    }

    // ---------------------------------------------------------------
    // Жизненный цикл
    // ---------------------------------------------------------------

    // Гарантирует, что API доступен. Ждёт завершения запуска (до 20 с).
    // Режим выбора эндпоинта — opencode-server-mode: «shared» — общий фоновый
    // сервис (сессии видны и TUI/CLI), «dedicated» — свой serve на окно.
    public async bool ensure_running () {
        var settings = SettingsService.get_instance ();
        if (!settings.opencode_enabled) {
            logger.info (LOG_DOMAIN, "Интеграция OpenCode отключена в настройках");
            set_state (OpenCodeState.FAILED);
            return false;
        }
        var mode = settings.opencode_server_mode == "dedicated" ? "dedicated" : "shared";
        if (mode != active_mode) {
            // настройка сменилась — отвязываемся от прежнего поставщика
            if (provider != null) {
                event_stream.stop ();
                provider.stop ();
                client.clear_endpoint ();
                running_session_id = "";
            }
            if (mode == "dedicated") {
                provider = (OpenCodeEndpointProvider) server;
            } else {
                provider = (OpenCodeEndpointProvider) discovery;
            }
            active_mode = mode;
            logger.info (LOG_DOMAIN, "Поставщик эндпоинта: %s".printf (
                mode == "dedicated" ? "выделенный serve" : "общий сервис"));
        }
        if (_state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY) {
            return true;
        }
        yield provider.start ();

        int waited = 0;
        while (provider.status == OpenCodeServerStatus.STARTING && waited < START_TIMEOUT_MS) {
            yield delay_ms (200);
            waited += 200;
        }
        return _state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY;
    }

    private async void verify_health (string url, OpenCodeEndpointProvider p) {
        // гонка при смене режима: событие от прежнего поставщика игнорируем
        if (p != provider) {
            return;
        }
        client.set_endpoint (url, p.password);
        bool ok = yield client.health_check ();
        if (p != provider) {
            return;
        }
        if (ok) {
            logger.info (LOG_DOMAIN, "Health-check пройден: " + url);
            p.mark_ready ();
            event_stream.start (url);
            if (restored_pending) {
                replay_restored.begin ();
            }
            refresh_agents.begin ();
            refresh_commands.begin ();
            if (current_session_id != "") {
                fetch_context_stats.begin (current_session_id);
            }
        } else {
            logger.error (LOG_DOMAIN, "Health-check /api/info не прошёл");
            p.stop ();
            set_state (OpenCodeState.FAILED);
        }
    }

    public void stop_server () {
        // в shared-режиме это «отключиться»: сервис-процесс нам не принадлежит —
        // не убиваем; гасим оба поставщика — активный всегда среди них
        server.stop ();
        discovery.stop ();
    }

    public void shutdown () {
        event_stream.stop ();
        server.stop ();
        discovery.stop ();
    }

    // ---------------------------------------------------------------
    // Работа с сессиями и промптами
    // ---------------------------------------------------------------

    // Создание сессии: в shared-режиме location передаётся явно в теле —
    // cwd общего сервиса не имеет отношения к проекту; в dedicated cwd сервера
    // и есть корень проекта, location не нужен
    private async string? create_project_session (string agent) {
        string? dir = active_mode == "shared" ? session.get_project_root_path () : null;
        return yield client.create_session (agent, dir);
    }

    public async void send_prompt (string text, string[]? file_uris = null) {
        var trimmed = text.strip ();
        if (trimmed == "") {
            return;
        }
        // Копия массива урн ДО первого await. Vala в async-трупампине сохраняет
        // параметр-массив по ссылке (_data_->file_uris = file_uris, без копии), а
        // вызывающий код вроде ask_about_range освобождает свой массив сразу за
        // .begin() — к моменту client.send_prompt (после yield ensure_running)
        // элементы уже free(). Проявлялось так: вложение уходило пустым, сервер
        // писал files:[], и модель не получала фрагмент вовсе.
        string[]? uris = null;
        if (file_uris != null && file_uris.length > 0) {
            uris = new string[file_uris.length];
            for (int i = 0; i < file_uris.length; i++) {
                uris[i] = file_uris[i];
            }
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return;
        }
        if (current_session_id == "") {
            var sid = yield create_project_session (current_agent);
            if (sid == null) {
                chat_model.add_note (_("Не удалось создать сессию"));
                return;
            }
            current_session_id = sid;
            restored_pending = false;
            chat_model.attach_session (sid);
            persist_session ();
            adopt_project_hint ();
            reset_context_stats ();
        }
        // идемпотентный id сообщения генерируем сами: сервер создаёт user-сообщение
        // с ним же, и эхо session.inbox.enqueued несёт inboxID == этот id — так
        // ChatModel отличает наше сообщение от внешних (TUI/CLI) и не дублирует
        string msg_id = make_msg_id ();
        chat_model.add_user_message (trimmed, msg_id, attach_labels (uris));
        set_state (OpenCodeState.BUSY);
        string? sent_id = yield client.send_prompt (current_session_id, trimmed, msg_id, uris);
        bool ok = sent_id != null;
        if (!ok) {
            // ID мог достаться от прежнего запуска opencode (сессии хранятся в
            // глобальном стораже) или оказаться валидным для другого сервера —
            // пересоздаём сессию один раз и повторяем отправку
            var fresh_sid = yield create_project_session (current_agent);
            if (fresh_sid != null) {
                current_session_id = fresh_sid;
                restored_pending = false;
                chat_model.attach_session (fresh_sid);
                persist_session ();
                adopt_project_hint ();
                sent_id = yield client.send_prompt (fresh_sid, trimmed, msg_id, uris);
                ok = sent_id != null;
            }
        }
        if (!ok) {
            if (_state == OpenCodeState.BUSY) {
                set_state (OpenCodeState.CONNECTED);
            }
            chat_model.add_note (_("Не удалось отправить сообщение"));
        }
    }

    // клиентский id сообщения в стиле серверных (msg_<hex14><hex10>): сервер
    // принимает свой id в теле prompt и использует его же в inboxID эха
    private string make_msg_id () {
        var ms = (uint64) (GLib.get_real_time () / 1000);
        var rand = new StringBuilder ();
        for (int i = 0; i < 5; i++) {
            rand.append_printf ("%02x", (uint) GLib.Random.int_range (0, 256));
        }
        return "msg_%014llx%s".printf (ms, rand.str);
    }

    // Контекстный запрос из редактора (M4.3): промпт + вложение
    // PromptInput.FileAttachment с диапазоном строк
    // (file:///path?start=N&end=M). Строки 1-базовые и включительные — проверено
    // на живом сервере 2.4.5: start=10&end=12 вернул ровно sed -n '10,12p'.
    // Так фрагмент попадает в контекст модели как файл, а не как пересказанный
    // текст: start_line/end_line == 0 → прикладываем файл целиком (без query);
    // attach_fragment == false → вложения нет вовсе, и в промпте прямо сказано
    // прочитать файл самому (для огромных выделений/файлов — см. application.vala)
    public void ask_about_range (string file_uri, int start_line, int end_line,
                                 Iide.OpenCodeAskKind kind, string extra = "",
                                 bool buffer_dirty = false, bool attach_fragment = true) {
        if (file_uri == "") {
            return;
        }
        string attach = file_uri;
        if (start_line > 0 && end_line >= start_line) {
            attach = "%s?start=%d&end=%d".printf (file_uri, start_line, end_line);
        }

        string name = file_uri;
        try {
            name = GLib.File.new_for_uri (file_uri).get_basename ();
        } catch (GLib.Error e) {
            // урну оставим как есть — имя нужно только для читаемого промпта
        }

        var prompt = new StringBuilder ();
        switch (kind) {
        case Iide.OpenCodeAskKind.EXPLAIN:
            if (attach_fragment) {
                prompt.append_printf ("Разбери код из приложенного фрагмента файла %s", name);
            } else {
                prompt.append_printf ("Разбери код в файле %s", name);
            }
            append_range_hint (prompt, start_line, end_line, attach_fragment);
            prompt.append (": что он делает, как устроен поток управления, "
                + "от каких внешних состояний зависит и какие у него побочные эффекты. "
                + "Отвечай по-русски. Ничего не редактируй — только разбор.");
            append_attach_note (prompt, start_line, end_line, attach_fragment);
            break;
        case Iide.OpenCodeAskKind.REFACTOR:
            if (attach_fragment) {
                prompt.append_printf ("Предложи рефакторинг кода из приложенного фрагмента файла %s",
                                      name);
            } else {
                prompt.append_printf ("Предложи рефакторинг кода в файле %s", name);
            }
            append_range_hint (prompt, start_line, end_line, attach_fragment);
            prompt.append (". Сначала — короткий список конкретных проблем и что "
                + "улучшает каждая правка, затем — изменённый фрагмент одним блоком кода. "
                + "Сам файл не редактируй: это предложение, правки подтвердит пользователь. "
                + "Отвечай по-русски.");
            append_attach_note (prompt, start_line, end_line, attach_fragment);
            break;
        case Iide.OpenCodeAskKind.FIX_DIAGNOSTICS:
            prompt.append_printf ("В файле %s есть диагностики LSP:\n%s\n", name, extra);
            if (attach_fragment) {
                prompt.append ("Исправь их в этом файле, опираясь на приложенный фрагмент. "
                    + "Если диагностика относится к коду вне приложенного диапазона — "
                    + "скажи об этом отдельно, не правь наугад. После правок кратко "
                    + "опиши причину каждой. Отвечай по-русски.");
            } else {
                prompt.append ("Исправь их в этом файле. Файл не приложен — он слишком "
                    + "большой; прочитай нужные участки сам (например read c offset/limit) "
                    + "и правь только по месту диагностик. После правок кратко опиши "
                    + "причину каждой. Отвечай по-русски.");
            }
            break;
        }
        if (buffer_dirty) {
            // редактор ещё не сохранил буфер — сервер читает файл с диска,
            // об этом надо сказать прямо, иначе разбор будет про старый код
            prompt.append (attach_fragment
                ? "\n\nВнимание: буфер в редакторе не сохранён, "
                  + "приложенный фрагмент взят с диска (возможно, устарел)."
                : "\n\nВнимание: буфер в редакторе не сохранён, файл на диске может "
                  + "отличаться от того, что видит пользователь.");
        }

        logger.info (LOG_DOMAIN, "Запрос из редактора: %s %s (%s%s)".printf (
            ask_kind_name (kind), file_uri,
            attach_mode_label (start_line, end_line, attach_fragment),
            buffer_dirty ? ", буфер не сохранён" : ""));
        // что реально уехало в модель — промпт целиком (первые строки) и урна
        // вложения: по этим строкам видно, не потерялся ли фрагмент
        logger.debug (LOG_DOMAIN, "Промпт из редактора: %s… | вложение: %s".printf (
            prompt.str.length > 110 ? prompt.str.substring (0, 110) : prompt.str,
            attach_fragment ? attach : "нет"));
        chat_model.add_note (_("💬 %s: %s").printf (ask_kind_title (kind), name));
        if (!attach_fragment) {
            // читателю чата видно, что контекст модель будет добывать сама
            chat_model.add_note (start_line > 0 && end_line >= start_line
                ? _("📎 Фрагмент не приложен (%d строк) — модель прочитает его сама")
                      .printf (end_line - start_line + 1)
                : _("📎 Файл не приложен (слишком большой) — модель прочитает его сама"));
        }
        if (attach_fragment) {
            string[] uris = { attach };
            send_prompt.begin (prompt.str, uris);
        } else {
            send_prompt.begin (prompt.str, null);
        }
    }

    private void append_range_hint (StringBuilder prompt, int start_line, int end_line,
                                    bool attached) {
        if (start_line > 0 && end_line >= start_line) {
            // append_printf, а не printf: StringBuilder.printf === g_string_printf,
            // он ЗАМЕНЯЕТ содержимое буфера — так теряется уже набранная первая
            // строка промпта (именно так из промпта исчезало имя файла)
            if (end_line == start_line) {
                prompt.append_printf (" (строка %d)", start_line);
            } else {
                prompt.append_printf (" (строки %d–%d)", start_line, end_line);
            }
        } else if (attached) {
            prompt.append (" (файл целиком)");
        } else {
            prompt.append (" во всём файле");
        }
    }

    // когда вложения нет (фрагмент/файл слишком большой) — об этом надо сказать
    // прямо, иначе задание повиснет без контекста: модель читает сама
    private void append_attach_note (StringBuilder prompt, int start_line, int end_line,
                                     bool attached) {
        if (attached) {
            return;
        }
        if (start_line > 0 && end_line >= start_line) {
            prompt.append_printf ("\n\nФрагмент не приложен — он слишком большой. "
                + "Прочитай строки %d–%d сам, например read c offset/limit.",
                start_line, end_line);
        } else {
            prompt.append ("\n\nФайл не приложен — он слишком большой. Прочитай его сам, "
                + "например read c offset/limit.");
        }
    }

    // как режим вложения выглядит в логе
    private static string attach_mode_label (int start_line, int end_line, bool attached) {
        if (!attached) {
            return "без вложения";
        }
        return start_line > 0 ? "%d-%d".printf (start_line, end_line) : "весь файл";
    }

    private string ask_kind_name (Iide.OpenCodeAskKind kind) {
        switch (kind) {
        case Iide.OpenCodeAskKind.EXPLAIN:
            return "explain";
        case Iide.OpenCodeAskKind.REFACTOR:
            return "refactor";
        default:
            return "fix-diagnostics";
        }
    }

    private string ask_kind_title (Iide.OpenCodeAskKind kind) {
        switch (kind) {
        case Iide.OpenCodeAskKind.EXPLAIN:
            return _("Объяснить выделение");
        case Iide.OpenCodeAskKind.REFACTOR:
            return _("Рефакторинг выделения");
        default:
            return _("Исправить диагностику");
        }
    }

    // подпись вложений под пузырьком пользователя: file:///…/foo.vala?start=10&end=12
    // → «📎 foo.vala:10-12» (строки 1-базовые — те же, что в промпте). Такую
    // урну сервер принимает и сам читает диапазон с диска (проверено на 2.4.5)
    // подпись вложений под пузырьком пользователя — общий формат с replay-историей,
    // сборка в OpenCodeClient.attach_labels (там же разбирается ?start=&end=)
    private string attach_labels (string[]? file_uris) {
        return OpenCodeClient.attach_labels (file_uris);
    }

    public void new_conversation () {
        current_session_id = "";
        restored_pending = false;
        set_session_title ("");
        reset_context_stats ();
        chat_model.new_conversation ();
        persist_session ();
        // положительная отметка: прежнее исполнение (если оно шло) продолжается на
        // сервере, но в чат его события больше не идут — это не потеря, а норма.
        // Без строки в логе пустой чат неотличим от утечки/облома
        if (running_session_id != "") {
            logger.info (LOG_DOMAIN,
                "Новый диалог: исполнение %s продолжается, его события в чат не пойдут"
                .printf (running_session_id));
        }
    }

    // удаление сессии из попапа истории (DELETE → 204). Занятую сессию не
    // удаляем: сначала прерывание, иначе обмен осиротеет посреди исполнения
    public async void delete_session (string sid) {
        if (sid == "") {
            return;
        }
        if (running_session_id == sid) {
            chat_model.add_note (_("Сессия выполняется — сначала прервите обмен, потом удаляйте"));
            return;
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return;
        }
        if (yield client.delete_session (sid)) {
            logger.info (LOG_DOMAIN, "Сессия удалена: " + sid);
            live_window.unset (sid);
            compacting.remove (sid);
            compacted_pending_note.remove (sid);
            if (sid == current_session_id) {
                new_conversation ();
            }
        } else {
            chat_model.add_note ("⚠ " + _("Удаление сессии не удалось"));
        }
    }

    // Подгрузка истории восстановленной сессии — сразу после первого
    // успешного health-check. Если к этому моменту в чате уже есть содержимое
    // (пользователь успел отправить промпт) — историю не подтираем.
    private async void replay_restored () {
        restored_pending = false;
        if (current_session_id == "") {
            return;
        }
        if (chat_model.items.n_items > 0) {
            return;
        }
        var parts = yield client.list_messages (current_session_id);
        if (chat_model.items.n_items > 0) {
            return;
        }
        if (parts.is_empty) {
            chat_model.add_note (_("История прежней сессии недоступна"));
            return;
        }
        chat_model.replay (parts);
        restore_pending_permissions (current_session_id);
        restore_pending_forms (current_session_id);
        fetch_current_title.begin (current_session_id);
    }

    // Список сессий: сервер отдаёт глобальный список; помечаем in_project
    // (project_id из bootstrap-события или location.directory == корень проекта)
    // и ставим проектные выше остальных
    public async Gee.ArrayList<OpenCodeSessionInfo> list_recent_sessions () {
        var result = new Gee.ArrayList<OpenCodeSessionInfo> ();
        if (!yield ensure_running ()) {
            return result;
        }
        var all = yield client.list_sessions ();
        var root_path = session.get_project_root_path ();
        int project_count = 0;
        foreach (var s in all) {
            if (s.sid == "") {
                continue;
            }
            s.in_project = (project_id != "" && s.project_id == project_id) ||
                           (s.location_dir != "" && root_path != null && s.location_dir == root_path);
            if (s.in_project) {
                project_count++;
            }
            result.add (s);
        }
        result.sort ((a, b) => {
            if (a.in_project != b.in_project) {
                return a.in_project ? -1 : 1;
            }
            if (a.time_updated != b.time_updated) {
                return a.time_updated < b.time_updated ? 1 : -1;
            }
            return 0;
        });
        logger.info (LOG_DOMAIN, "История сессий: всего %d, проекта %d (корень %s)".printf (
            all.size, project_count, root_path ?? ""));
        return result;
    }

    // Переключение на существующую сессию с подгрузкой её истории
    public async bool switch_session (string sid) {
        if (sid == "") {
            return false;
        }
        // Раньше вход в сессию с идущим обменом был запрещён (кроме случаев
        // «ждёт ответа» и компакции): replay терял незакрытую часть ответа.
        // По решению юзера (06.12) вход разрешён, а незакрытые части подхватывает
        // replay (adopt_inflight_text/reasoning) — живой хвост продолжает тот же
        // блок. Размышления незакрытой части при этом всё равно не видны: сервер
        // дописывает их только по закрытии (замер mid-run: reasoning пустой при
        // 569 пришедших дельтах) — об этом пишет заметка из replay.
        if (running_session_id != "" && running_session_id == sid) {
            logger.info (LOG_DOMAIN, "Вход в сессию с идущим обменом: %s".printf (sid));
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return false;
        }
        var parts = yield client.list_messages (sid);
        restored_pending = false;
        current_session_id = sid;
        persist_session ();
        chat_model.new_conversation ();
        chat_model.attach_session (sid);
        if (parts.is_empty) {
            chat_model.add_note (_("Сообщений в этой сессии нет"));
        } else {
            chat_model.replay (parts);
        }
        restore_pending_permissions (sid);
        restore_pending_forms (sid);
        fetch_current_title.begin (sid);
        // статистика окна относится к просматриваемой сессии: иначе строка
        // «Контекст» остаётся с цифрами прежней сессии до первого её события
        fetch_context_stats.begin (sid);
        // фоновые компакции: идущая — предупреждаем, завершённая — отдаём
        // заметку, которую не смогли показать в момент события
        if (compacting.contains (sid)) {
            chat_model.add_note (_("🗜 В этой сессии сейчас сжимается контекст — историю можно смотреть, новый обмен начнётся после завершения"));
        }
        if (compacted_pending_note.remove (sid)) {
            chat_model.add_note (_("🗜 В этой сессии сервер сжал контекст. Размер окна показан прикидкой, уточнится на следующем шаге модели"));
        }
        // состояние отражает просматриваемую сессию: если выполнение открыто
        // для неё — BUSY, иначе CONNECTED (running_session_id может указывать
        // на фоновую сессию — в этом случае BUSY показывать не за что)
        // Подхваченный из истории незакрытый обмен тоже даёт BUSY: мы могли не
        // видеть его старт, потому что сессию только что открыли
        if (running_session_id == sid || chat_model.get_inflight_msg () != "") {
            set_state (OpenCodeState.BUSY);
            if (chat_model.get_inflight_msg () != "") {
                // обмен вполне мог закрыться ровно пока мы читали историю — его
                // событие окончилось, когда сессию ещё не смотрели. Без
                // перепроверки спиннер и BUSY залипнут до следующего переключения
                string mid = chat_model.get_inflight_msg ();
                Timeout.add (2500, () => {
                    settle_inflight_check.begin (sid, mid);
                    return Source.REMOVE;
                });
            }
        } else if (_state == OpenCodeState.BUSY) {
            set_state (OpenCodeState.CONNECTED);
        }
        return true;
    }

    // Перепроверка по истории: подхваченный при входе обмен уже закрыт сервером?
    private async void settle_inflight_check (string sid, string msg_id) {
        if (current_session_id != sid || chat_model.get_inflight_msg () != msg_id) {
            return;
        }
        var parts = yield client.list_messages (sid);
        bool open = false;
        bool seen = false;
        foreach (var p in parts) {
            if (p.msg_id == msg_id) {
                seen = true;
                if (p.in_flight) {
                    open = true;
                }
            }
        }
        if (!seen || open) {
            return;   // обмен ещё идёт — его закроет живое событие
        }
        chat_model.settle_finished_inflight ();
        if (running_session_id != sid && _state == OpenCodeState.BUSY) {
            set_state (OpenCodeState.CONNECTED);
        }
    }

    private void set_session_title (string title) {
        if (title == current_session_title) {
            return;
        }
        current_session_title = title;
        session_title_changed (title);
    }

    // Название через REST — при восстановлении/переключении сессии события
    // session.renamed уже не будет (оно приходило давно, на заре сессии)
    private async void fetch_current_title (string sid) {
        var t = yield client.get_session_title (sid);
        if (sid == current_session_id) {
            set_session_title (t);
        }
    }

    // -------------------------------------------------------------------
    // Режимы (агенты)
    // -------------------------------------------------------------------

    public async void refresh_agents () {
        var all = yield client.fetch_agents ();
        // сразу после старта сервер ещё резолвит конфиг — агенты могут
        // отдаваться пустыми, повторяем через паузу (один раз)
        if (all.is_empty) {
            logger.info (LOG_DOMAIN, "Агенты пустые — повтор через 2с");
            yield delay_ms (2000);
            all = yield client.fetch_agents ();
        }
        var visible = new Gee.ArrayList<OpenCodeAgentInfo> ();
        foreach (var a in all) {
            if (a.mode == "primary" && !a.hidden) {
                visible.add (a);
            }
        }
        agents = visible;
        var ids = new Gee.ArrayList<string> ();
        foreach (var a in visible) {
            ids.add (a.id);
        }
        logger.info (LOG_DOMAIN, "Режимы (primary): %s".printf (string.joinv (", ", ids.to_array ())));
        agents_changed ();
    }

    // сверка режима просматриваемой сессии с серверным session.agent —
    // внешний переключатель (TUI Tab) может не порождать session.agent.selected;
    // вызывается на execution.started и молча сходится к авторитетному значению
    private async void refresh_session_agent (string sid) {
        if (sid == "" || sid != current_session_id || !client.has_endpoint) {
            return;
        }
        var info = yield client.get_session (sid);
        if (info == null || sid != current_session_id) {
            return;
        }
        if (info.agent != "" && info.agent != current_agent) {
            logger.info (LOG_DOMAIN, "Режим сверен с сервером: %s → %s (внешняя смена агента)".printf (
                current_agent, info.agent));
            current_agent = info.agent;
            agents_changed ();
        }
    }

    public async void set_agent (string agent_id) {
        if (agent_id == "") {
            return;
        }
        // локально сразу: годится и как режим следующей создаваемой сессии
        bool changed = agent_id != current_agent;
        logger.info (LOG_DOMAIN, "Режим: %s → %s (сессия %s)".printf (
            current_agent, agent_id, current_session_id));
        current_agent = agent_id;
        if (changed) {
            agents_changed ();
        }
        if (current_session_id != "") {
            bool ok = yield client.set_session_agent (current_session_id, agent_id);
            if (!ok) {
                chat_model.add_note (_("Не удалось переключить режим"));
            }
        }
    }

    // Отображаемое имя текущего режима
    public string agent_display () {
        foreach (var a in agents) {
            if (a.id == current_agent) {
                return a.name != "" ? a.name : a.id;
            }
        }
        return current_agent;
    }

    // -------------------------------------------------------------------
    // Slash-команды: встроенные (rename/undo/compact/help) + серверные
    // -------------------------------------------------------------------

    public async void refresh_commands () {
        var list = yield client.fetch_commands ();
        if (list.is_empty) {
            yield delay_ms (1500);
            list = yield client.fetch_commands ();
        }
        server_commands = list;
        logger.info (LOG_DOMAIN, "Серверные команд: %d".printf (list.size));
        commands_changed ();
    }

    private static string[] builtin_names () {
        return { "rename", "undo", "compact", "session", "new", "help" };
    }

    // полный список для автодополнения/справки: встроенные + серверные
    public Gee.ArrayList<OpenCodeCommandInfo> all_commands () {
        var result = new Gee.ArrayList<OpenCodeCommandInfo> ();
        foreach (var n in builtin_names ()) {
            var info = new OpenCodeCommandInfo ();
            info.name = n;
            switch (n) {
            case "rename":
                info.description = _("переименовать текущую сессию");
                break;
            case "undo":
                info.description = _("убрать последний обмен из контекста");
                break;
            case "compact":
                info.description = _("сжать контекст (compaction)");
                break;
            case "session":
                info.description = _("список сессий (как попап «История»)");
                break;
            case "new":
                info.description = _("новая сессия (короткий алиас /session new)");
                break;
            case "help":
                info.description = _("список команд");
                break;
            }
            result.add (info);
        }
        foreach (var c in server_commands) {
            bool dup = false;
            foreach (var r in result) {
                if (r.name == c.name) {
                    dup = true;
                    break;
                }
            }
            if (!dup) {
                result.add (c);
            }
        }
        return result;
    }

    // Выполнить slash-команду (текст вида "/name args"). Возвращает true, если
    // текст — команда (панель не отправляет его как промпт).
    public async bool run_slash_command (string text) {
        if (!text.has_prefix ("/")) {
            return false;
        }
        var body = text.substring (1).strip ();
        if (body == "") {
            return false;
        }
        string name = body, args = "";
        int sp = body.index_of (" ");
        if (sp >= 0) {
            name = body.substring (0, sp);
            args = body.substring (sp + 1).strip ();
        }

        switch (name) {
        case "help":
            chat_model.add_note (_("Команды: ") + collect_commands_help ());
            return true;
        case "rename":
            if (current_session_id == "") {
                chat_model.add_note (_("Нет активной сессии"));
                return true;
            }
            if (args == "") {
                chat_model.add_note (_("Использование: /rename <название>"));
                return true;
            }
            if (yield client.set_session_title (current_session_id, args)) {
                set_session_title (args);
            } else {
                chat_model.add_note (_("Переименование не удалось"));
            }
            return true;
        case "compact":
            if (current_session_id == "") {
                chat_model.add_note (_("Нет активной сессии"));
                return true;
            }
            if (yield client.compact_session (current_session_id)) {
                chat_model.add_note (_("Запрошено сжатие контекста"));
            } else {
                chat_model.add_note (_("Сжатие контекста не удалось"));
            }
            return true;
        case "undo":
            undo_last_exchange.begin ();
            return true;
        case "new":
            new_conversation ();
            chat_model.add_note (_("Начата новая сессия"));
            return true;
        case "session":
            // /session new — то же, что /new; /session — список в чат
            if (args == "new") {
                new_conversation ();
                chat_model.add_note (_("Начата новая сессия"));
                return true;
            }
            list_sessions_note.begin ();
            return true;
        default:
            break;
        }

        // серверная/кастомная команда из .opencode/command и встроенные серверные
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return true;
        }
        if (current_session_id == "") {
            var sid = yield create_project_session (current_agent);
            if (sid == null) {
                chat_model.add_note (_("Не удалось создать сессию"));
                return true;
            }
            current_session_id = sid;
            restored_pending = false;
            chat_model.attach_session (sid);
            persist_session ();
            adopt_project_hint ();
        }
        var res = yield client.execute_command (current_session_id, name, args);
        if (res == null) {
            chat_model.add_note ("⚠ " + _("Команда /") + name + " не выполнена (нет такой команды или ошибка выполнения)");
            if (server_commands.is_empty) {
                refresh_commands.begin ();
            }
        }
        return true;
    }

    // /session — список сессий прямо в чат (проектные первыми, пометка «[каталог]»)
    private async void list_sessions_note () {
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return;
        }
        var sessions = yield list_recent_sessions ();
        if (sessions.is_empty) {
            chat_model.add_note (_("Сессий нет"));
            return;
        }
        var parts = new Gee.ArrayList<string> ();
        int n = 0;
        foreach (var s in sessions) {
            if (n >= 12) {
                break;
            }
            n++;
            var title = s.title != "" ? s.title : _("без названия");
            var cur = s.sid == current_session_id ? " ← " + _("текущая") : "";
            var where = s.in_project ? "" : " [" + GLib.Path.get_basename (s.location_dir) + "]";
            parts.add (title + where + cur);
        }
        chat_model.add_note (_("Сессии: ") + string.joinv ("; ", parts.to_array ()) +
                             " " + _("(переключение — попап «История» в шапке)"));
    }

    private string collect_commands_help () {
        var parts = new Gee.ArrayList<string> ();
        foreach (var c in all_commands ()) {
            parts.add ("/" + c.name + (c.description != "" ? " — " + c.description : ""));
        }
        return string.joinv ("; ", parts.to_array ());
    }

    // undo как в TUI: staged revert последнего сообщения пользователя + commit
    private async void undo_last_exchange () {
        if (current_session_id == "") {
            chat_model.add_note (_("Нет активной сессии"));
            return;
        }
        var msgs = yield client.list_messages (current_session_id);
        string last_user_msg = "";
        foreach (var p in msgs) { // список хронологический (сортировка в клиенте)
            if (p.role == "user" && p.msg_id != "") {
                last_user_msg = p.msg_id;
            }
        }
        if (last_user_msg == "") {
            chat_model.add_note (_("Нечего отменять"));
            return;
        }
        bool ok = yield client.revert_stage (current_session_id, last_user_msg);
        if (ok) {
            ok = yield client.revert_commit (current_session_id);
        }
        if (ok) {
            chat_model.add_note (_("Откат (undo): последний обмен убран из контекста сервера"));
            fetch_context_stats.begin (current_session_id);
        } else {
            chat_model.add_note ("⚠ " + _("Откат не удался"));
        }
    }

    // -------------------------------------------------------------------
    // Статистика контекстного окна
    // -------------------------------------------------------------------

    // live-событие usage.updated: {sessionID, cost, tokens{input,output,
    // reasoning,cache{read,write}}} (форма зафиксирована OpenAPI)
    private void update_context_from_usage (Json.Object? data) {
        if (data == null) {
            return;
        }
        var esid = (data.has_member ("sessionID") &&
                    data.get_member ("sessionID").get_value_type () == typeof (string))
            ? data.get_string_member ("sessionID") : "";
        if (esid != "" && esid != current_session_id) {
            return;
        }
        var t = event_object_member (data, "tokens");
        if (t == null) {
            return;
        }
        int64 inp = json_int64 (t, "input");
        int64 out = json_int64 (t, "output");
        int64 reas = json_int64 (t, "reasoning");
        int64 cache_read = 0, cache_write = 0;
        var cache = t.get_member ("cache");
        if (cache != null && cache.get_node_type () == Json.NodeType.OBJECT) {
            cache_read = json_int64 (cache.get_object (), "read");
            cache_write = json_int64 (cache.get_object (), "write");
        }
        // ВАЖНО: usage.updated — кумулятивные итог по сессии, причём событие
        // прилетает несколько раз за обмен и с частичными значениями (проверено
        // на живом стенде: 502 → 6015 → 6645 за один prompt+compact). Размером
        // контекстного окна оно быть не может: окно меряется токенами последнего
        // ШАГА модели (session.step.ended). Сюда идут только итоги сессии.
        session_tok_total = inp + cache_read + cache_write + out + reas;
        // cost тоже кумулятивный — принимаем монотонное максимум-присваивание
        if (data.has_member ("cost")) {
            var cn = data.get_member ("cost");
            double c = 0.0;
            if (cn.get_value_type () == typeof (double)) {
                c = cn.get_value ().get_double ();
            } else if (cn.get_value_type () == typeof (int64)) {
                c = (double) cn.get_value ().get_int64 ();
            }
            if (c > session_cost) {
                session_cost = c;
            }
        }
        logger.debug (LOG_DOMAIN, "Итог сессии: токенов %lld (sid=%s)".printf (
            session_tok_total, esid));
        context_stats_changed ();
    }

    // live-событие session.step.ended: {sessionID, assistantMessageID, finish,
    // tokens{input,output,reasoning,cache{read,write}}, cost} — токены ровно
    // одного шага модели, не накопительные. Именно вход последнего шага
    // (input + кэш-чтение + рассуждение) занимает контекстное окно прямо сейчас.
    private void update_window_from_step (Json.Object? data) {
        var esid = event_session_id (data);
        if (esid == "") {
            return;
        }
        var t = event_object_member (data, "tokens");
        if (t == null) {
            return;
        }
        int64 inp = json_int64 (t, "input");
        int64 reas = json_int64 (t, "reasoning");
        int64 cache_read = 0;
        var cache = t.get_member ("cache");
        if (cache != null && cache.get_node_type () == Json.NodeType.OBJECT) {
            cache_read = json_int64 (cache.get_object (), "read");
        }
        int64 window = inp + cache_read + reas;
        live_window[esid] = window;
        logger.debug (LOG_DOMAIN, "Шаг модели: окно %lld токенов (sid=%s)".printf (
            window, esid));
        if (esid != current_session_id) {
            return;
        }
        tok_input = inp;
        tok_output = json_int64 (t, "output");
        tok_reasoning = reas;
        tok_cache_read = cache_read;
        context_used = window;
        context_stats_changed ();
    }

    private void reset_context_stats () {
        context_used = 0;
        session_tok_total = 0;
        session_cost = 0.0;
        tok_input = 0;
        tok_output = 0;
        tok_reasoning = 0;
        tok_cache_read = 0;
        context_stats_changed ();
    }

    // стартовое/обновлённое состояние сессии: токлены последнего обмена +
    // лимит контекста модели из резолвнутого конфига
    private async void fetch_context_stats (string sid) {
        if (sid != current_session_id) {
            return;
        }
        var all = yield client.list_sessions ();
        OpenCodeSessionInfo found = null;
        foreach (var s in all) {
            if (s.sid == sid) {
                found = s;
                break;
            }
        }
        if (found == null) {
            return;
        }
        // Session.Info.tokens кумулятивен по обмену — за размер окна берём
        // tokens последнего assistant-сообщения (шаг модели):
        // input + cache.read + reasoning
        var parts = yield client.list_messages (sid);
        OpenCodeHistoryPart last_step = null;
        OpenCodeHistoryPart base_step = null, marker = null, after_marker = null;
        foreach (var p in parts) {
            if (p.role == "compaction") {
                marker = p;
                after_marker = null; // компакций может быть несколько — считаем после последней
                continue;
            }
            if (p.tok_input > 0 || p.tok_cache_read > 0) {
                int64 part_sum = p.tok_input + p.tok_cache_read;
                // база = минимальный «вход+кэш» по сессии: это и есть неизменяемая
                // часть промпта (система+инструменты) плюс самый короткий обмен;
                // первый обмен для этого слишком ненадёжен (бывает надутым)
                if (base_step == null || part_sum < base_step.tok_input + base_step.tok_cache_read) {
                    base_step = p;
                }
                last_step = p;
                if (marker != null) {
                    after_marker = p;
                }
            }
        }
        if (last_step != null) {
            tok_input = last_step.tok_input;
            tok_output = last_step.tok_output;
            tok_reasoning = last_step.tok_reasoning;
            tok_cache_read = last_step.tok_cache_read;
            context_used = last_step.tok_input + last_step.tok_cache_read +
                           last_step.tok_reasoning;
        } else {
            tok_input = found.tok_input;
            tok_output = found.tok_output;
            tok_reasoning = found.tok_reasoning;
            tok_cache_read = found.tok_cache_read;
            context_used = found.tok_input + found.tok_cache_read + found.tok_reasoning;
        }
        if (marker != null && after_marker == null) {
            // в истории компакция «прикрывает» старые сообщения маркером, а
            // сервер из контекста их больше не подаёт: реальное окно сейчас —
            // база (системный промпт+инструменты, оценивается по самому
            // короткому обмену сессии) плюс сводка. Это оценка, до первого
            // реального шага после сжатия
            int64 base_est = base_step != null ? base_step.tok_input + base_step.tok_cache_read : 0;
            int64 est = base_est > 0 ? base_est + marker.tok_output
                                     : marker.tok_input + marker.tok_cache_read;
            if (last_step != null) {
                int64 pre = last_step.tok_input + last_step.tok_cache_read +
                            last_step.tok_reasoning;
                if (est > pre) {
                    est = pre; // сжатие никогда не увеличивает окно
                }
            }
            context_used = est;
            logger.debug (LOG_DOMAIN, "Окно после компакции: оценка ~%lld (база %lld, сводка %lld, sid=%s)".printf (
                est, base_est, marker.tok_output, sid));
        }
        // живой замер последнего шага точнее исторической оценки: токены
        // assistant-сообщения суммируются по всем его шагам и удваивают кэш
        int64 live = live_window.has_key (sid) ? (live_window[sid] ?? -1) : -1;
        if (live >= 0) {
            context_used = live;
        }
        session_tok_total = found.tok_input + found.tok_output + found.tok_reasoning +
                            found.tok_cache_read + found.tok_cache_write;
        if (found.agent != "" && found.agent != current_agent) {
            current_agent = found.agent;
            agents_changed ();
        }
        // модель сессии проставляется сервером только после первого обмена;
        // для «чистых» сессий берём её из последнего assistant-сообщения,
        // затем — из конфига по умолчанию
        if (found.model_provider == "" || found.model_id == "") {
            foreach (var p in parts) {
                if (p.model_id != "") {
                    found.model_id = p.model_id;
                    found.model_provider = p.model_provider;
                }
            }
        }
        if (found.model_provider == "" || found.model_id == "") {
            var dm = yield client.default_model ();
            if (dm != null) {
                found.model_provider = dm[0];
                found.model_id = dm[1];
            }
        }
        // лимит модели — через кэш (endpoint /api/model пуст для самодеятельных
        // провайдеров, limit живёт в резолвнутом конфиге)
        int64 limit = 0;
        if (found.model_provider != "" && found.model_id != "") {
            var key = found.model_provider + "/" + found.model_id;
            limit = limit_cache.has_key (key) ? (limit_cache[key] ?? 0) : 0;
            if (limit == 0) {
                limit = yield client.get_model_context_limit (found.model_provider, found.model_id);
                limit_cache[key] = limit;
            }
        }
        context_limit = limit;
        if (sid == current_session_id) {
            logger.info (LOG_DOMAIN, "Контекст: использовано %lld, лимит %lld (%s/%s)".printf (
                context_used, context_limit, found.model_provider, found.model_id));
            context_stats_changed ();
        }
    }

    // объект-поле события (или null, если поля нет / он не объект)
    private static Json.Object? event_object_member (Json.Object? ev, string key) {
        if (ev == null || !ev.has_member (key)) {
            return null;
        }
        var node = ev.get_member (key);
        if (node == null || node.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        return node.get_object ();
    }

    // причина компакции из события: auto — автоматически по переполнению,
    // manual — вручную (slash-команда /compact или POST .../compact)
    private static string compaction_reason (Json.Object? ev) {
        var r = (ev != null && ev.has_member ("reason") &&
                 ev.get_member ("reason").get_value_type () == typeof (string))
            ? ev.get_string_member ("reason") : "";
        switch (r) {
        case "auto":
            return "автоматически";
        case "manual":
            return "вручную";
        default:
            return r != "" ? r : "неизвестно";
        }
    }

    private static int64 json_int64 (Json.Object obj, string key) {
        if (!obj.has_member (key)) {
            return 0;
        }
        var node = obj.get_member (key);
        if (node.get_value_type () == typeof (int64)) {
            return node.get_value ().get_int64 ();
        }
        if (node.get_value_type () == typeof (double)) {
            return (int64) node.get_value ().get_double ();
        }
        return 0;
    }

    public async void interrupt_current () {
        // прерывать нужно именно ту сессию, где идёт выполнение (это может быть
        // и та, которую уже покинули)
        var target = running_session_id != "" ? running_session_id : current_session_id;
        if (target != "") {
            logger.info (LOG_DOMAIN, "Прерывание сессии: " + target);
            bool ok = yield client.interrupt_session (target);
            // детерминированное закрытие BUSY: SSE-терминал (execution.interrupted)
            // обычно приходит в ту же секунду, но по поведению сервера он не
            // гарантирован — без этого шапка докручивает спиннер до следующего
            // обмена. set_state идемпотентен — кто первый, того и валетка
            if (ok && running_session_id == target) {
                running_session_id = "";
                if (_state == OpenCodeState.BUSY
                    && (target == current_session_id)) {
                    set_state (OpenCodeState.CONNECTED);
                }
            }
        }
    }

    private async void reply_permission (string request_id, string decision) {
        if (current_session_id == "" || request_id == "") {
            return;
        }
        bool ok = yield client.reply_permission (current_session_id, request_id, decision);
        chat_model.mark_permission_replied (request_id, ok ? "sent" : "failed");
        if (!ok) {
            logger.warning (LOG_DOMAIN, "Не удалось отправить решение по разрешению " + request_id);
        }
    }

    // ---------------------------------------------------------------
    // Вспомогательные
    // ---------------------------------------------------------------

    // ---------------------------------------------------------------
    // Сохранение/восстановление: .iide/opencode.json
    // (отдельно от workspace.json — по образцу lsp.json; запись сразу при
    // смене сессии, чтобы пережить падение приложения)
    // ---------------------------------------------------------------

    private GLib.File session_state_file () {
        return session.get_iide_dir ().get_child (SESSION_FILE_NAME);
    }

    private void load_persisted_session () {
        var file = session_state_file ();
        if (!file.query_exists (null)) {
            return;
        }
        try {
            uint8[] contents;
            file.load_contents (null, out contents, null);
            var parser = new Json.Parser ();
            parser.load_from_data ((string) contents, -1);
            var root = parser.get_root ();
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                return;
            }
            var obj = root.get_object ();
            var node = obj.has_member ("session_id") ? obj.get_member ("session_id") : null;
            if (node == null || node.get_value_type () != typeof (string)) {
                return;
            }
            var sid = node.get_string ();
            if (sid != null && sid != "") {
                current_session_id = sid;
                chat_model.attach_session (sid);
                restored_pending = true;
                logger.info (LOG_DOMAIN, "Восстановлена сессия из .iide/opencode.json: " + sid);
            }
        } catch (GLib.Error e) {
            logger.warning (LOG_DOMAIN, "Не удалось прочитать .iide/opencode.json: " + e.message);
        }
    }

    private void persist_session () {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("session_id");
        builder.add_string_value (current_session_id);
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var json = generator.to_data (null);

        try {
            var dir = session.get_iide_dir ();
            if (!dir.query_exists (null)) {
                dir.make_directory_with_parents (null);
            }
            session_state_file ().replace_contents (json.data, null, false, FileCreateFlags.NONE, null);
        } catch (GLib.Error e) {
            logger.warning (LOG_DOMAIN, "Не удалось записать .iide/opencode.json: " + e.message);
        }
    }

    // Незакрытые permission-запросы сессии — показываем их в чате заново
    // (сервер держит запрос до ответа, но событие permission.asked при
    // переподключении не переигрывается)
    private async void restore_pending_permissions (string sid) {
        if (sid == "" || sid != current_session_id) {
            return;
        }
        var perms = yield client.list_permissions (sid);
        foreach (var p in perms) {
            chat_model.add_permission (p);
        }
        if (!perms.is_empty) {
            logger.info (LOG_DOMAIN, "Восстановлено незакрытых permission-запросов: %d".printf (perms.size));
            notify_attention ();
        }
    }

    // Незакрытые опросы (question) сессии: GET /api/session/{sid}/form —
    // сервер держит форму до ответа, а form.created при переподключении
    // не переигрывается; без этого сессия стоит занятой навечно
    private async void restore_pending_forms (string sid) {
        if (sid == "" || sid != current_session_id) {
            return;
        }
        var forms = yield client.list_forms (sid);
        foreach (var f in forms) {
            chat_model.add_form (f);
        }
        if (!forms.is_empty) {
            logger.info (LOG_DOMAIN, "Восстановлено незакрытых опросов: %d".printf (forms.size));
            notify_attention ();
        }
    }

    // ответ на форму: POST /api/session/{sid}/form/{fid}/reply (204 при успехе)
    private async void send_form_answer (string fid, string answer_json) {
        if (current_session_id == "" || !yield ensure_running ()) {
            var it0 = chat_model.find_form (fid);
            if (it0 != null) {
                it0.mark ("failed", null);
            }
            chat_model.add_note (_("Сервер OpenCode недоступен — ответ не отправлен"));
            return;
        }
        bool ok = yield client.reply_form (current_session_id, fid, answer_json);
        logger.info (LOG_DOMAIN, "Ответ на опрос %s: %s".printf (fid, ok ? "ok" : "ошибка"));
        var it = chat_model.find_form (fid);
        if (it != null && ok) {
            // сервер ещё пришлёт form.replied — помечаем как отправленный,
            // сворачивать будет именно событие (с формулировкой сервера)
            it.mark ("sent", it.summary_of (null));
        } else if (it != null) {
            it.mark ("failed", null);
        }
        notify_attention ();
    }

    // отмена опроса: DELETE /api/session/{sid}/form/{fid}
    private async void cancel_form_request (string fid) {
        if (current_session_id == "" || !yield ensure_running ()) {
            var it0 = chat_model.find_form (fid);
            if (it0 != null) {
                it0.mark ("failed", null);
            }
            return;
        }
        bool ok = yield client.cancel_form (current_session_id, fid,
                                           _("опрос отклонён пользователем"));
        logger.info (LOG_DOMAIN, "Отмена опроса %s: %s".printf (fid, ok ? "ok" : "ошибка"));
        var it = chat_model.find_form (fid);
        if (it != null && !ok) {
            it.mark ("failed", null);
        }
        notify_attention ();
    }

    // projectID из create_session — пригодляется, если событие project.updated
    // ещё не приходило (bootstrap-кластер сервер отдаёт не при каждом подключении)
    private void adopt_project_hint () {
        if (project_id == "" && client.project_id_hint != "") {
            project_id = client.project_id_hint;
            logger.info (LOG_DOMAIN, "ID проекта из create_session: " + project_id);
        }
    }

    // сессия, в которой прямо сейчас идёт выполнение (пусто — не выполняется)
    private string running_session_id = "";

    private static string event_session_id (Json.Object? data) {
        // общий разбор сессии кадра (у form.created sessionID вложен в data.form)
        string? sid = OpenCodeClient.event_sid (data);
        return sid ?? "";
    }

    // относится ли локация события к проекту этого окна. Общий сервис держит одно
    // SSE-соединение на все проекты, поэтому одемой сверки по sessionID мало.
    // Считаем своими и вложенные папки (TUI/CLI, запущенный в подпапке проекта),
    // и родительские (если iide открыл подпапку проекта, к которому идёт TUI).
    // Пустая локация (кадр без location, dedicated-сервер) — считаем своей
    private bool own_location (string loc_dir) {
        if (loc_dir == "") {
            return true;
        }
        string? root = session.get_project_root_path ();
        if (root == null || root == "" || loc_dir == root) {
            return true;
        }
        return loc_dir.has_prefix (root + "/") || root.has_prefix (loc_dir + "/");
    }

    private void set_state (OpenCodeState s) {
        if (_state != s) {
            logger.info (LOG_DOMAIN, "Состояние: %s → %s (сессия %s, выполнение %s)".printf (
                state_name (_state), state_name (s), current_session_id,
                running_session_id != "" ? running_session_id : "нет"));
            _state = s;
            state_changed (s);
        }
    }

    private static string state_name (OpenCodeState s) {
        switch (s) {
        case OpenCodeState.OFF:
            return "выключен";
        case OpenCodeState.STARTING:
            return "запуск";
        case OpenCodeState.CONNECTED:
            return "подключён";
        case OpenCodeState.BUSY:
            return "выполняется";
        case OpenCodeState.FAILED:
            return "ошибка";
        default:
            return "?";
        }
    }

    private async void delay_ms (int ms) {
        var source = new TimeoutSource (ms);
        source.set_callback (delay_ms.callback);
        source.attach ();
        yield;
    }
}
