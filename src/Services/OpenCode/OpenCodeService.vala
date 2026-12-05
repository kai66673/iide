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

public class Iide.OpenCodeService : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE";
    private const int START_TIMEOUT_MS = 20000;
    private const string SESSION_FILE_NAME = "opencode.json"; // в каталоге .iide/

    private weak WindowSession session;
    private weak LoggerService logger;

    public OpenCodeServer server { get; private set; }
    public OpenCodeClient client { get; private set; }
    public OpenCodeEventStream event_stream { get; private set; }
    public OpenCodeChatModel chat_model { get; private set; }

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

    public OpenCodeService (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;
        this.agents = new Gee.ArrayList<OpenCodeAgentInfo> ();
        this.server_commands = new Gee.ArrayList<OpenCodeCommandInfo> ();
        this.limit_cache = new Gee.HashMap<string, int64?> ();

        this.server = new OpenCodeServer (session);
        this.client = new OpenCodeClient (logger);
        this.event_stream = new OpenCodeEventStream (client, logger);
        this.chat_model = new OpenCodeChatModel (session);

        server.url_detected.connect ((url) => {
            verify_health.begin (url);
        });
        server.status_changed.connect ((status) => {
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
        server.process_exited.connect (() => {
            event_stream.stop ();
            client.clear_endpoint ();
            if (_state == OpenCodeState.BUSY) {
                chat_model.add_note (_("Сервер OpenCode завершился"));
            }
        });
        server.start_error.connect ((message) => {
            chat_model.add_note (message);
        });

        event_stream.event.connect ((type, data, source) => {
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
                // это нужно и для корректного прерывания, и для переключения
                var xsid = event_session_id (data);
                running_session_id = xsid != "" ? xsid : current_session_id;
                if (xsid == "" || xsid == current_session_id) {
                    set_state (OpenCodeState.BUSY);
                }
                break;
            case "session.execution.succeeded":
            case "session.execution.failed":
            case "session.execution.interrupted": {
                var xsid = event_session_id (data);
                if (running_session_id != "" && (xsid == "" || xsid == running_session_id)) {
                    running_session_id = "";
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
            case "form.created":
                logger.info (LOG_DOMAIN, "Вопрос от модели: ждём ответа пользователя");
                notify_attention ();
                break;
            case "form.replied":
            case "form.cancelled":
            case "permission.replied":
                notify_attention ();
                break;
            case "session.usage.updated":
                update_context_from_usage (data);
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
            case "session.compaction.ended":
                // после сжатия контекста стало меньше — пересчитываем
                if (current_session_id != "") {
                    fetch_context_stats.begin (current_session_id);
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

    // ---------------------------------------------------------------
    // Жизненный цикл
    // ---------------------------------------------------------------

    // Гарантирует, что API доступен. Ждёт завершения запуска (до 20 с).
    public async bool ensure_running () {
        var settings = SettingsService.get_instance ();
        if (!settings.opencode_enabled) {
            logger.info (LOG_DOMAIN, "Интеграция OpenCode отключена в настройках");
            set_state (OpenCodeState.FAILED);
            return false;
        }
        if (_state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY) {
            return true;
        }
        yield server.start ();

        int waited = 0;
        while (server.status == OpenCodeServerStatus.STARTING && waited < START_TIMEOUT_MS) {
            yield delay_ms (200);
            waited += 200;
        }
        return _state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY;
    }

    private async void verify_health (string url) {
        client.set_endpoint (url, server.password);
        bool ok = yield client.health_check ();
        if (ok) {
            logger.info (LOG_DOMAIN, "Health-check пройден: " + url);
            server.mark_ready ();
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
            server.stop ();
            set_state (OpenCodeState.FAILED);
        }
    }

    public void stop_server () {
        server.stop ();
    }

    public void shutdown () {
        event_stream.stop ();
        server.stop ();
    }

    // ---------------------------------------------------------------
    // Работа с сессиями и промптами
    // ---------------------------------------------------------------

    public async void send_prompt (string text) {
        var trimmed = text.strip ();
        if (trimmed == "") {
            return;
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return;
        }
        if (current_session_id == "") {
            var sid = yield client.create_session (current_agent);
            if (sid == null) {
                chat_model.add_note (_("Не удалось создать сессию"));
                return;
            }
            current_session_id = sid;
            restored_pending = false;
            chat_model.attach_session (sid);
            persist_session ();
            adopt_project_hint ();
            context_used = 0;
            session_cost = 0;
            context_stats_changed ();
        }
        chat_model.add_user_message (trimmed);
        set_state (OpenCodeState.BUSY);
        bool ok = yield client.send_prompt (current_session_id, trimmed);
        if (!ok) {
            // ID мог достаться от прежнего запуска opencode (сессии хранятся в
            // глобальном стораже) или оказаться валидным для другого сервера —
            // пересоздаём сессию один раз и повторяем отправку
            var fresh_sid = yield client.create_session (current_agent);
            if (fresh_sid != null) {
                current_session_id = fresh_sid;
                restored_pending = false;
                chat_model.attach_session (fresh_sid);
                persist_session ();
                adopt_project_hint ();
                ok = yield client.send_prompt (fresh_sid, trimmed);
            }
        }
        if (!ok) {
            if (_state == OpenCodeState.BUSY) {
                set_state (OpenCodeState.CONNECTED);
            }
            chat_model.add_note (_("Не удалось отправить сообщение"));
        }
    }

    public void new_conversation () {
        current_session_id = "";
        restored_pending = false;
        set_session_title ("");
        context_used = 0;
        session_cost = 0;
        chat_model.new_conversation ();
        persist_session ();
        context_stats_changed ();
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
        // formerly: отказ при любом BUSY — из-за этого переключение «умирало»,
        // если событие окончания выполнения потерялось. Теперь отказ только для
        // той сессии, в которой прямо сейчас идёт обмен.
        if (running_session_id != "" && running_session_id == sid) {
            // Исключение: сессия может быть «в работе» и не завершаться потому,
            // что ждёт ответа пользователя (карточка permission или форма).
            // В такую сессию заходить как раз обязательно — иначе карточку
            // негде закрыть и сессия зависнет навсегда.
            bool awaiting_input = false;
            var pending_perms = yield client.list_permissions (sid);
            if (!pending_perms.is_empty) {
                awaiting_input = true;
            } else {
                var pending_forms = yield client.list_forms (sid);
                awaiting_input = !pending_forms.is_empty;
            }
            if (!awaiting_input) {
                chat_model.add_note (_("В этой сессии сейчас выполняется обмен — дождись его окончания"));
                return false;
            }
            logger.info (LOG_DOMAIN, "Переключение в сессию, ждущую ответа (незакрытые запросы): %s".printf (sid));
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
        // состояние отражает просматриваемую сессию: если выполнение открыто
        // для неё — BUSY, иначе CONNECTED (running_session_id может указывать
        // на фоновую сессию — в этом случае BUSY показывать не за что)
        if (running_session_id == sid) {
            set_state (OpenCodeState.BUSY);
        } else if (_state == OpenCodeState.BUSY) {
            set_state (OpenCodeState.CONNECTED);
        }
        return true;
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
            var sid = yield client.create_session (current_agent);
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
        var tokens = data.get_member ("tokens");
        if (tokens == null || tokens.get_node_type () != Json.NodeType.OBJECT) {
            return;
        }
        var t = tokens.get_object ();
        tok_input = json_int64 (t, "input");
        tok_output = json_int64 (t, "output");
        tok_reasoning = json_int64 (t, "reasoning");
        int64 cache_read = 0, cache_write = 0;
        var cache = t.get_member ("cache");
        if (cache != null && cache.get_node_type () == Json.NodeType.OBJECT) {
            cache_read = json_int64 (cache.get_object (), "read");
            cache_write = json_int64 (cache.get_object (), "write");
        }
        tok_cache_read = cache_read;
        // usage.updated кумулятивен для сессии — в окно идёт последний шаг
        // (input+cache+reasoning), общий объём копится в session_tok_total
        context_used = tok_input + cache_read + tok_reasoning;
        session_tok_total += tok_input + cache_read + cache_write + tok_output + tok_reasoning;
        if (data.has_member ("cost")) {
            var cn = data.get_member ("cost");
            if (cn.get_value_type () == typeof (double)) {
                session_cost += cn.get_value ().get_double ();
            } else if (cn.get_value_type () == typeof (int64)) {
                session_cost += (double) cn.get_value ().get_int64 ();
            }
        }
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
        foreach (var p in parts) {
            if (p.tok_input > 0 || p.tok_cache_read > 0) {
                last_step = p;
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
            yield client.interrupt_session (target);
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
        if (data == null || !data.has_member ("sessionID") ||
            data.get_member ("sessionID").get_value_type () != typeof (string)) {
            return "";
        }
        return data.get_string_member ("sessionID");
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
