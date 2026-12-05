/*
 * Управляет процессом `opencode serve` (один сервер на окно = на проект).
 * Порт выбирается случайно (--port 0), URL вычитывается из stdout процесса:
 *   "server listening on http://127.0.0.1:<порт>"
 * Пароль сервера генерируется нами и передаётся через OPENCODE_SERVER_PASSWORD,
 * поэтому он известен заранее и парсить его из stdout не нужно.
 * Статус READY устанавливает уже сервис-слой после health-check /api/info.
 */

public enum Iide.OpenCodeServerStatus {
    STOPPED,    // процесс не запущен
    STARTING,   // процесс запущен, URL/health ещё не подтверждены
    READY,      // API отвечает (отмечено сервисом через mark_ready)
    FAILED      // бинарник не найден или не прошёл health-check
}

public class Iide.OpenCodeServer : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE";
    private const int SIGTERM_NUM = 15; // SIGTERM

    private weak WindowSession session;
    private weak LoggerService logger;

    private GLib.Subprocess? process = null;
    private Regex? url_regex = null;

    private bool user_stopping = false;
    private bool collected = false; // процесс завершён и GLib забрал статус (после wait_async)
    private uint restart_source_id = 0;
    private int restart_attempt = 0;

    public string base_url { get; private set; default = ""; }
    public string password { get; private set; default = ""; }
    public OpenCodeServerStatus status { get; private set; default = OpenCodeServerStatus.STOPPED; }

    // URL извлечён из stdout — сервис-слой должен сделать health-check и вызвать mark_ready ()
    public signal void url_detected (string url);
    public signal void status_changed (OpenCodeServerStatus status);
    public signal void process_exited (int code);
    public signal void start_error (string message);

    public OpenCodeServer (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;
        try {
            this.url_regex = new Regex ("server listening on (http://\\S+)");
        } catch (RegexError e) {
            logger.error (LOG_DOMAIN, "Внутренняя ошибка регулярного выражения: " + e.message);
        }
    }

    // ---------------------------------------------------------------
    // Запуск / остановка
    // ---------------------------------------------------------------

    public async bool start () {
        if (process != null) {
            // уже запускаемся или работаем
            return status == OpenCodeServerStatus.STARTING || status == OpenCodeServerStatus.READY;
        }

        var binary = locate_binary ();
        if (binary == null) {
            logger.error (LOG_DOMAIN, "Бинарник opencode не найден в PATH");
            change_status (OpenCodeServerStatus.FAILED);
            start_error (_("Бинарник opencode не найден в PATH"));
            return false;
        }

        user_stopping = false;
        password = generate_password ();

        var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_PIPE);
        // API сервера location-scoped: сервер привязан к своему cwd — это корень проекта
        launcher.set_cwd (session.get_project_root_path ());
        launcher.setenv ("OPENCODE_SERVER_PASSWORD", password, true);

        try {
            process = launcher.spawnv ({ binary, "serve", "--port", "0" });
        } catch (GLib.Error e) {
            process = null;
            logger.error (LOG_DOMAIN, "Не удалось запустить opencode serve: " + e.message);
            change_status (OpenCodeServerStatus.FAILED);
            start_error (e.message);
            return false;
        }

        logger.info (LOG_DOMAIN, "Запуск: %s serve --port 0 (cwd=%s)".printf (binary, session.get_project_root_path ()));
        collected = false;
        change_status (OpenCodeServerStatus.STARTING);

        var out_pipe = process.get_stdout_pipe ();
        var err_pipe = process.get_stderr_pipe ();
        if (out_pipe != null) {
            read_stdout.begin (new DataInputStream (out_pipe));
        }
        if (err_pipe != null) {
            read_stderr.begin (new DataInputStream (err_pipe));
        }
        poll_exit.begin ();
        return true;
    }

    // Сервис подтвердил здоровье API — сервер полностью готов
    public void mark_ready () {
        restart_attempt = 0;
        change_status (OpenCodeServerStatus.READY);
    }

    public void stop () {
        user_stopping = true;
        if (restart_source_id != 0) {
            Source.remove (restart_source_id);
            restart_source_id = 0;
        }
        base_url = "";
        if (process != null && !collected) {
            process.send_signal (SIGTERM_NUM); // Posix.Signal.TERM из posix.vapi, у нас он не подключён
        }
        change_status (OpenCodeServerStatus.STOPPED);
    }

    // ---------------------------------------------------------------
    // Чтение stdout/stderr процесса
    // ---------------------------------------------------------------

    private async void read_stdout (DataInputStream stream) {
        try {
            size_t len;
            string? line;
            while ((line = yield stream.read_line_utf8_async (Priority.DEFAULT, null, out len)) != null) {
                MatchInfo? mi = null;
                if (url_regex != null && url_regex.match (line, 0, out mi) && mi != null) {
                    var url_part = mi.fetch (1);
                    if (url_part != null && base_url == "") {
                        base_url = url_part.dup ();
                        logger.info (LOG_DOMAIN, "API-эндпоинт: " + base_url);
                        url_detected (base_url);
                    }
                }
                logger.debug (LOG_DOMAIN + "-SERVE", line);
            }
        } catch (GLib.Error e) {
            logger.debug (LOG_DOMAIN, "Поток stdout закрыт: " + e.message);
        }
    }

    private async void read_stderr (DataInputStream stream) {
        try {
            size_t len;
            string? line;
            while ((line = yield stream.read_line_utf8_async (Priority.DEFAULT, null, out len)) != null) {
                logger.debug (LOG_DOMAIN + "-SERVE-ERR", line);
            }
        } catch (GLib.Error e) {
            // stderr закрылся — не страшно
        }
    }

    // ---------------------------------------------------------------
    // Мониторинг завершения и авторестарт
    // ---------------------------------------------------------------

    private async void poll_exit () {
        var p = process; // сильная локальная ссылка
        if (p == null) {
            return;
        }
        // get_if_exited валиден только после сбора статуса — дожидаемся через wait_async
        try {
            yield p.wait_async (null);
        } catch (GLib.Error e) {
            logger.debug (LOG_DOMAIN, "Ожидание процесса прервано: " + e.message);
        }
        if (process != p) {
            // процесс уже заменён/сброшен другим путём — выходим
            return;
        }
        collected = true;
        int code = 0;
        if (p.get_if_exited ()) {
            code = p.get_exit_status ();
        }
        process = null;
        base_url = "";

        logger.info (LOG_DOMAIN, "Процесс opencode завершился (код %d)".printf (code));
        process_exited (code);

        var was_active = status == OpenCodeServerStatus.READY || status == OpenCodeServerStatus.STARTING;
        if (!user_stopping && was_active) {
            schedule_restart ();
        } else {
            change_status (OpenCodeServerStatus.STOPPED);
        }
    }

    private void schedule_restart () {
        restart_attempt++;
        if (restart_attempt > 3) {
            logger.error (LOG_DOMAIN, "Перезапуск opencode serve не удался (3 попытки)");
            change_status (OpenCodeServerStatus.FAILED);
            return;
        }
        var delay = 1000 << (restart_attempt - 1);
        logger.warning (LOG_DOMAIN, "Неожиданное завершение — перезапуск через %d мс (попытка %d)".printf (delay, restart_attempt));
        change_status (OpenCodeServerStatus.STARTING);
        restart_source_id = Timeout.add (delay, () => {
            restart_source_id = 0;
            start.begin ();
            return Source.REMOVE;
        });
    }

    // ---------------------------------------------------------------
    // Вспомогательные
    // ---------------------------------------------------------------

    private string? locate_binary () {
        var settings = SettingsService.get_instance ();
        var custom = settings.opencode_binary_path;
        if (custom != null && custom != "") {
            if (FileUtils.test (custom, FileTest.IS_REGULAR | FileTest.IS_EXECUTABLE)) {
                return custom;
            }
            logger.warning (LOG_DOMAIN, "Указанный бинарник opencode недоступен: " + custom);
        }
        var found = Environment.find_program_in_path ("opencode");
        if (found != null) {
            return found;
        }
        // известная раскладка mise и типичные пользовательские пути
        string[] fallbacks = {
            Path.build_filename (Environment.get_home_dir (), ".local/share/mise/shims/opencode"),
            Path.build_filename (Environment.get_home_dir (), ".local/bin/opencode"),
            "/usr/local/bin/opencode",
        };
        foreach (var candidate in fallbacks) {
            if (FileUtils.test (candidate, FileTest.IS_REGULAR | FileTest.IS_EXECUTABLE)) {
                return candidate;
            }
        }
        return null;
    }

    private string generate_password () {
        var chars = "abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789";
        var sb = new StringBuilder ();
        for (int i = 0; i < 32; i++) {
            sb.append_c (chars[Random.int_range (0, (int) chars.length)]);
        }
        return sb.str;
    }

    private void change_status (OpenCodeServerStatus s) {
        if (status != s) {
            status = s;
            status_changed (s);
        }
    }
}
