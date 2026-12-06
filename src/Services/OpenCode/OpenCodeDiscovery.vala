/*
 * Discovery-источник эндпоинта общего фонового сервиса opencode
 * (того же, к которому подключаются TUI/CLI — сессии с ними общие).
 *
 * Общий сервис регистрирует себя в $XDG_STATE_HOME/opencode/service.json:
 *   {"id","version","url","pid","password"} — пароль в файле открытый
 * (файл принадлежит пользователю), HTTP Basic: username произвольный
 * непустой + этот пароль (проверено curl на v2.4.5).
 *
 * Порядок «подняться и подключиться»:
 *  1. прочитать регистрацию; если pid жив и GET /api/info с паролем
 *     отвечает — эндпоинт принят (url_detected);
 *  2. иначе — запуск «opencode service start» (короткая команда, сервис
 *     живёт независимо от iide), при ненулевом коде — фолбэк
 *     «opencode serve --service»; дальше поллинг регистрации до 20 с.
 *
 * Живой сервис переживает рестарт (новый порт/пароль) — следим за каталогом
 * регистрации (FileMonitor на каталоге, а не на файле: атомарная перезапись
 * файлового монитора не переживает) + периодическая проверка pid.
 * Чужой процесс мы НЕ убиваем: stop() — это только «отключиться».
 */

// Статусы источника эндпоинта — общие для обоих режимов
public enum Iide.OpenCodeServerStatus {
    STOPPED,    // не подключены (для discovery — процесс не наш, «остановлен» = отключены)
    STARTING,   // идёт поиск/подъём эндпоинта, health-check ещё не подтверждён
    READY,      // API отвечает (отмечено сервисом через mark_ready)
    FAILED      // бинарник не найден или health-check не прошёл
}

// Поиск бинарника opencode — общий для обоих режимов запуска
public class Iide.OpenCodeBinary : GLib.Object {
    public static string? find (LoggerService? logger) {
        var settings = SettingsService.get_instance ();
        var custom = settings.opencode_binary_path;
        if (custom != null && custom != "") {
            if (FileUtils.test (custom, FileTest.IS_REGULAR | FileTest.IS_EXECUTABLE)) {
                return custom;
            }
            if (logger != null) {
                logger.warning ("OPENCODE", "Указанный бинарник opencode недоступен: " + custom);
            }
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
}

// Общий контракт источника API-эндпоинта: выделенный процесс serve
// (OpenCodeServer) или общий фоновый сервис (OpenCodeDiscovery).
// Сервис-слой работает только с ним.
public interface Iide.OpenCodeEndpointProvider : GLib.Object {
    // protected set — Валa требует совместные аксессоры у реализующих классов
    public abstract string base_url { get; protected set; }
    public abstract string password { get; protected set; }
    public abstract OpenCodeServerStatus status { get; protected set; }

    // эндпоинт найден/сменился — сервисный слой делает health-check и mark_ready
    public abstract signal void url_detected (string url);
    public abstract signal void status_changed (OpenCodeServerStatus status);
    // эндпоинт пропал (процесс умер / регистрация снята) — код для лога
    public abstract signal void endpoint_lost (int code);
    public abstract signal void start_error (string message);

    public abstract async bool start ();
    public abstract void mark_ready ();
    public abstract void stop ();
}

public class Iide.OpenCodeDiscovery : GLib.Object, OpenCodeEndpointProvider {
    private const string LOG_DOMAIN = "OPENCODE-SVC";
    private const int START_POLL_MS = 500;
    private const int START_TIMEOUT_MS = 20000;
    private const int LIVENESS_SEC = 10;
    private const int RESYNC_DEBOUNCE_MS = 300;

    private weak LoggerService logger;
    private weak OpenCodeClient client;

    private bool user_stopping = false;
    private bool starting_now = false; // один вход в start() одновременно
    private bool restarting = false;   // идёт собственный цикл переподключения

    private FileMonitor? dir_monitor = null;
    private uint liveness_source = 0;
    private uint resync_source = 0;

    private string registered_id = ""; // id из файла регистрации — защита от шума перезаписи
    private int registered_pid = 0;

    public string base_url { get; protected set; default = ""; }
    public string password { get; protected set; default = ""; }
    // версия сервера из /api/info — для индикатора «общий сервис vX»
    public string service_version { get; private set; default = ""; }
    public OpenCodeServerStatus status { get; protected set; default = OpenCodeServerStatus.STOPPED; }

    // сигналы url_detected / status_changed / endpoint_lost / start_error
    // объявлены в OpenCodeEndpointProvider и наследуются — здесь эмитятся

    public OpenCodeDiscovery (LoggerService logger, OpenCodeClient client) {
        this.logger = logger;
        this.client = client;
    }

    // ---------------------------------------------------------------
    // Файл регистрации общего сервиса
    // ---------------------------------------------------------------

    private class Registration {
        public string id = "";
        public string url = "";
        public string password = "";
        public string version = "";
        public int pid = 0;
    }

    private static GLib.File registration_dir () {
        return GLib.File.new_for_path (Environment.get_user_state_dir ()).get_child ("opencode");
    }

    private static GLib.File registration_file () {
        return registration_dir ().get_child ("service.json");
    }

    private static string? str_member (Json.Object o, string key) {
        if (!o.has_member (key)) {
            return null;
        }
        var node = o.get_member (key);
        if (node == null || node.get_value_type () != typeof (string)) {
            return null;
        }
        return node.get_string ();
    }

    private Registration? read_registration () {
        var file = registration_file ();
        if (!file.query_exists (null)) {
            return null;
        }
        try {
            uint8[] contents;
            file.load_contents (null, out contents, null);
            var parser = new Json.Parser ();
            parser.load_from_data ((string) contents, -1);
            var root = parser.get_root ();
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                return null;
            }
            var o = root.get_object ();
            var reg = new Registration ();
            reg.id = str_member (o, "id") ?? "";
            reg.url = str_member (o, "url") ?? "";
            reg.password = str_member (o, "password") ?? "";
            reg.version = str_member (o, "version") ?? "";
            if (o.has_member ("pid")) {
                var pn = o.get_member ("pid");
                if (pn.get_value_type () == typeof (int64)) {
                    reg.pid = (int) pn.get_int ();
                }
            }
            if (reg.url == "" || reg.password == "") {
                return null;
            }
            return reg;
        } catch (GLib.Error e) {
            logger.warning (LOG_DOMAIN, "Не удалось прочитать регистрацию сервиса: " + e.message);
            return null;
        }
    }

    private static bool pid_alive (int pid) {
        if (pid <= 0) {
            return true; // pid не указан — не отрицает валидность
        }
        if (!FileUtils.test ("/proc", FileTest.IS_DIR)) {
            return true; // не Linux — проверка pid неприменима, полагаемся на health-check
        }
        return FileUtils.test ("/proc/" + pid.to_string (), FileTest.IS_DIR);
    }

    // health-check кандидата общим клиентом (заодно проставляет endpoint —
    // сервисный слой в verify_health повторит его же значением)
    private async bool probe (Registration reg) {
        client.set_endpoint (reg.url, reg.password);
        if (!(yield client.health_check ())) {
            return false;
        }
        service_version = client.server_version;
        return true;
    }

    private void adopt (Registration reg) {
        base_url = reg.url;
        password = reg.password;
        registered_id = reg.id;
        registered_pid = reg.pid;
        watch_registration_dir ();
        arm_liveness ();
        logger.info (LOG_DOMAIN, "Общий сервис: %s (v%s, pid %d)".printf (
            base_url, service_version != "" ? service_version : reg.version, reg.pid));
        url_detected (base_url);
    }

    private void drop_endpoint (int code) {
        base_url = "";
        password = "";
        registered_id = "";
        registered_pid = 0;
        client.clear_endpoint ();
        endpoint_lost (code);
    }

    // ---------------------------------------------------------------
    // Запуск / остановка
    // ---------------------------------------------------------------

    public async bool start () {
        if (starting_now) {
            // параллельный вход (ensure_running + liveness/resync) — ждём основной цикл
            while (starting_now) {
                yield delay_ms (100);
            }
            return status == OpenCodeServerStatus.STARTING || status == OpenCodeServerStatus.READY;
        }
        if (status == OpenCodeServerStatus.READY) {
            return true;
        }

        starting_now = true;
        user_stopping = false;
        change_status (OpenCodeServerStatus.STARTING);
        try {
            var reg = read_registration ();
            if (reg != null && pid_alive (reg.pid) && yield probe (reg)) {
                adopt (reg);
                return true;
            }

            // регистрации нет или эндпоинт мёртв (stale-файл после kill сервиса)
            var binary = OpenCodeBinary.find (logger);
            if (binary == null) {
                logger.error (LOG_DOMAIN, "Бинарник opencode не найден — общий сервис не поднять");
                change_status (OpenCodeServerStatus.FAILED);
                start_error (_("Бинарник opencode не найден в PATH"));
                return false;
            }

            logger.info (LOG_DOMAIN, "Общий сервис не живёт — запускаю «opencode service start»");
            int code = yield run_and_wait ({ binary, "service", "start" });
            if (code != 0) {
                logger.warning (LOG_DOMAIN,
                    "«service start» завершился кодом %d — фолбэк «serve --service»".printf (code));
                spawn_detached ({ binary, "serve", "--service" });
            }

            int waited = 0;
            while (waited < START_TIMEOUT_MS && !user_stopping) {
                yield delay_ms (START_POLL_MS);
                waited += START_POLL_MS;
                reg = read_registration ();
                if (reg != null && pid_alive (reg.pid) && yield probe (reg)) {
                    adopt (reg);
                    return true;
                }
            }
            if (!user_stopping) {
                logger.error (LOG_DOMAIN, "Общий сервис так и не зарегистрировался");
                change_status (OpenCodeServerStatus.FAILED);
                start_error (_("Не удалось поднять общий сервис opencode"));
            }
            return false;
        } finally {
            starting_now = false;
        }
    }

    // короткая команда с пайпами: про drained-вывод в debug-лог, дождаться выхода
    private async int run_and_wait (string[] argv) {
        var launcher = new SubprocessLauncher (SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_PIPE);
        GLib.Subprocess proc;
        try {
            proc = launcher.spawnv (argv);
        } catch (GLib.Error e) {
            logger.error (LOG_DOMAIN, "Не удалось запустить «%s»: %s".printf (argv[1] ?? "", e.message));
            return -1;
        }
        var out_pipe = proc.get_stdout_pipe ();
        var err_pipe = proc.get_stderr_pipe ();
        if (out_pipe != null) {
            drain.begin (new DataInputStream (out_pipe), false);
        }
        if (err_pipe != null) {
            drain.begin (new DataInputStream (err_pipe), true);
        }
        try {
            yield proc.wait_async (null);
        } catch (GLib.Error e) {
            logger.debug (LOG_DOMAIN, "Ожидание «service start» прервано: " + e.message);
        }
        return proc.get_if_exited () ? proc.get_exit_status () : -1;
    }

    // вывод команд запуска сервиса в debug-лог (не логировать строку с паролем)
    private async void drain (DataInputStream stream, bool is_stderr) {
        try {
            size_t len;
            string? line;
            while ((line = yield stream.read_line_utf8_async (Priority.DEFAULT, null, out len)) != null) {
                if (line.contains ("password")) {
                    continue;
                }
                logger.debug (LOG_DOMAIN + "-START", line);
            }
        } catch (GLib.Error e) {
            // поток закрылся — нормально
        }
    }

    // фолбэк: serve --service может не быть короткой командой — запускаем
    // без пайпов, дальнейшую судьбу отслеживаем по файлу регистрации
    private void spawn_detached (string[] argv) {
        var launcher = new SubprocessLauncher (SubprocessFlags.NONE);
        try {
            launcher.spawnv (argv);
        } catch (GLib.Error e) {
            logger.error (LOG_DOMAIN, "Не удалось запустить «serve --service»: " + e.message);
        }
    }

    public void mark_ready () {
        change_status (OpenCodeServerStatus.READY);
    }

    // только отключиться: общий сервис нам не принадлежит — не убиваем
    public void stop () {
        user_stopping = true;
        disarm_monitor ();
        disarm_liveness ();
        if (resync_source != 0) {
            Source.remove (resync_source);
            resync_source = 0;
        }
        base_url = "";
        password = "";
        registered_id = "";
        registered_pid = 0;
        change_status (OpenCodeServerStatus.STOPPED);
    }

    // ---------------------------------------------------------------
    // Наблюдение за живой регистрацией
    // ---------------------------------------------------------------

    private void watch_registration_dir () {
        disarm_monitor ();
        var dir = registration_dir ();
        try {
            if (!dir.query_exists (null)) {
                dir.make_directory_with_parents (null);
            }
        } catch (GLib.Error e) {
            // каталог мог появиться между проверкой и созданием — не беда
        }
        try {
            dir_monitor = dir.monitor (FileMonitorFlags.NONE, null);
            dir_monitor.changed.connect (on_dir_changed);
        } catch (GLib.Error e) {
            logger.debug (LOG_DOMAIN, "Мониторинг каталога регистрации недоступен: " + e.message);
            dir_monitor = null;
        }
    }

    private void disarm_monitor () {
        if (dir_monitor != null) {
            dir_monitor.cancel ();
            dir_monitor = null;
        }
    }

    private void on_dir_changed (GLib.File file, GLib.File? other_file, FileMonitorEvent event_type) {
        if (user_stopping) {
            return;
        }
        var name = file.get_basename ();
        if (name != null && name != "service.json") {
            return; // прочие файлы каталога состояния — не наши
        }
        schedule_resync ();
    }

    private void schedule_resync () {
        if (resync_source != 0) {
            return;
        }
        resync_source = Timeout.add (RESYNC_DEBOUNCE_MS, () => {
            resync_source = 0;
            resync.begin ();
            return Source.REMOVE;
        });
    }

    // регистрация изменилась/исчезла — проверить, тот ли это эндпоинт;
    // сервис перезапустился (новый порт/пароль) → сброс и переподключение
    private async void resync () {
        if (user_stopping || restarting || starting_now) {
            return;
        }
        var reg = read_registration ();
        if (reg != null && reg.id == registered_id && reg.url == base_url &&
            reg.password == password && pid_alive (reg.pid)) {
            return; // файл перезаписан тем же содержимым — шум
        }
        if (status != OpenCodeServerStatus.READY && status != OpenCodeServerStatus.STARTING) {
            return; // мы не подключены — на чужие изменения не реагируем
        }
        logger.warning (LOG_DOMAIN, "Регистрация общего сервиса изменилась — переподключение");
        drop_endpoint (-1);
        revive.begin ();
    }

    // переподключение к изменившемуся/пропавшему сервису: сброс и полный start
    private async void revive () {
        if (restarting || starting_now) {
            return;
        }
        restarting = true;
        yield start ();
        restarting = false;
    }

    private void arm_liveness () {
        if (liveness_source != 0) {
            return;
        }
        liveness_source = Timeout.add_seconds (LIVENESS_SEC, () => {
            if (!user_stopping && !restarting && !starting_now &&
                status == OpenCodeServerStatus.READY && registered_pid > 0 &&
                !pid_alive (registered_pid)) {
                logger.warning (LOG_DOMAIN, "Процесс общего сервиса (pid %d) мёртв".printf (registered_pid));
                drop_endpoint (-2);
                revive.begin (); // start сам поднимет сервис через «service start»
            }
            return Source.CONTINUE;
        });
    }

    private void disarm_liveness () {
        if (liveness_source != 0) {
            Source.remove (liveness_source);
            liveness_source = 0;
        }
    }

    private void change_status (OpenCodeServerStatus s) {
        if (status != s) {
            status = s;
            status_changed (s);
        }
    }

    private async void delay_ms (int ms) {
        var source = new TimeoutSource (ms);
        source.set_callback (delay_ms.callback);
        source.attach ();
        yield;
    }
}
