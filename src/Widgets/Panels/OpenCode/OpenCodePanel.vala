/*
 * Панель-инструменталка OpenCode: чат (виртуальный список айтемов) + поле
 * промпта поверх v2 API локального `opencode serve`. Расположение по умолчанию — END.
 */

// Обёртка над стилистически устаревшим статическим методом (тот же приём, что в application.vala)
[CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
extern void add_provider_to_display_for_opencode (Gdk.Display display, Gtk.StyleProvider provider, uint priority);

public class Iide.OpenCodePanel : BasePanel {
    private weak LoggerService oc_logger;   // DEBUG-строки перерисовки шапки
    private Gtk.Button state_button;
    private Gtk.Spinner state_spinner;
    private Gtk.Image state_image;
    private Gtk.Label session_title_label;
    private Gtk.Button server_button;
    private Gtk.Label server_info_label;
    private Gtk.Button diff_button;
    private Gtk.MenuButton agent_button;
    private Gtk.Popover agent_popover;
    private Gtk.Box agent_pop_body;
    private Gtk.Label context_label;
    private Gtk.ProgressBar context_bar;
    private Gtk.Box context_box;
    private Gtk.MenuButton history_button;
    private Gtk.Popover history_popover;
    private Gtk.Box history_body;
    private Gee.HashMap<Gtk.ListBoxRow, string> history_row_sids;
    private OpenCodePromptInput prompt_input;
    private OpenCodeService service;

    private static bool css_installed = false;

    public OpenCodePanel (WindowSession session) {
        base (session, "OpenCode", "chat-message-new-symbolic");
        can_maximize = true;
        history_row_sids = new Gee.HashMap<Gtk.ListBoxRow, string> ();

        service = session.opencode_service;
        oc_logger = session.logger_service;

        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        root.set_margin_start (6);
        root.set_margin_end (6);
        root.set_margin_top (6);
        root.set_margin_bottom (6);
        root.add_css_class ("opencode-panel");

        // --- шапка: индикатор состояния + название сессии + управление ---
        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);

        // индикатор состояния вместо текстовой строки «OpenCode: подключён»:
        // спиннер во время выполнения (клик — прервать с подтверждением),
        // галочка в готовности, warning когда ждём ответ пользователя,
        // крест при ошибке. SpinnerButton в vapi Vala 0.56 отсутствует —
        // collected: Spinner+Image в обычной плоской кнопке
        state_button = new Gtk.Button ();
        state_button.add_css_class ("flat");
        state_button.add_css_class ("state-indicator");
        state_button.valign = Gtk.Align.CENTER;
        var state_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        state_spinner = new Gtk.Spinner ();
        state_image = new Gtk.Image ();
        state_box.append (state_spinner);
        state_box.append (state_image);
        state_button.child = state_box;
        state_button.clicked.connect (confirm_interrupt);

        // название текущей сессии (генерируется сервером) — акцентировано,
        // цвет названия отражает состояние сессии
        session_title_label = new Gtk.Label ("");
        session_title_label.add_css_class ("session-title");
        session_title_label.ellipsize = Pango.EllipsizeMode.END;
        session_title_label.hexpand = true;
        session_title_label.xalign = 0;
        // placeholder вместо скрытия: без активной сессии label не схлопывается
        // в ноль, и кнопки шапки не съезжают влево (удаление/новая сессия)
        session_title_label.label = _("новый диалог");
        session_title_label.add_css_class ("dim-label");

        // метка эндпоинта: общий фоновый сервис или свой serve + версия сервера
        server_info_label = new Gtk.Label ("");
        server_info_label.add_css_class ("dim-label");
        server_info_label.add_css_class ("caption");
        // шапка панели не должна расширяться из-за версии сервера: узкая
        // панель в доке и так на пределе
        server_info_label.ellipsize = Pango.EllipsizeMode.END;
        server_info_label.max_width_chars = 16;
        server_info_label.width_chars = 9;
        server_info_label.valign = Gtk.Align.CENTER;
        server_info_label.visible = false;

        server_button = new Gtk.Button.with_label (_("Запустить"));
        server_button.clicked.connect (() => {
            if (service.state == OpenCodeState.OFF || service.state == OpenCodeState.FAILED) {
                service.ensure_running.begin ();
            } else {
                service.stop_server ();
            }
        });

        var session_button = new Gtk.Button.from_icon_name ("list-add-symbolic");
        session_button.add_css_class ("flat");
        session_button.tooltip_text = _("Новый диалог");
        session_button.clicked.connect (() => {
            service.new_conversation ();
        });

        // режим (агент): build/plan — POST /api/session/{sid}/agent
        agent_button = new Gtk.MenuButton ();
        agent_button.add_css_class ("flat");
        agent_button.tooltip_text = _("Режим (агент)");
        agent_button.label = service.agent_display ();
        agent_popover = new Gtk.Popover ();
        // set_parent здесь не нужен: MenuButton.popover = … сам делает popover
        // своим ребёнком (двойной set_parent → Gtk-CRITICAL gtk_widget_set_parent)
        agent_pop_body = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
        agent_pop_body.margin_top = 4;
        agent_pop_body.margin_bottom = 4;
        agent_pop_body.margin_start = 4;
        agent_pop_body.margin_end = 4;
        agent_popover.set_child (agent_pop_body);
        agent_button.popover = agent_popover;
        agent_button.notify.connect ((pspec) => {
            if (pspec.name == "active" && agent_button.active) {
                populate_agents ();
            }
        });

        // История сессий: список проектовых сессий opencode (включая созданные
        // снаружи — через TUI/CLI), клик по строке — переключение с replay
        history_button = new Gtk.MenuButton ();
        history_button.icon_name = "document-open-recent-symbolic";
        history_button.add_css_class ("flat");
        history_button.tooltip_text = _("История сессий");
        history_popover = new Gtk.Popover ();
        // (set_parent не нужен — см. про agent_popover)
        history_body = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        history_body.width_request = 360;
        history_body.margin_top = 6;
        history_body.margin_bottom = 6;
        history_body.margin_start = 6;
        history_body.margin_end = 6;
        history_popover.set_child (history_body);
        history_button.popover = history_popover;
        // MenuButton::activate при кастомном popover не срабатывает (он про
        // menu-модель) — ловим момент открытия по active
        history_button.notify.connect ((pspec) => {
            if (pspec.name == "active" && history_button.active) {
                populate_history.begin ();
            }
        });
        history_popover.closed.connect (() => {
            clear_history_body ();
        });
        history_row_sids.clear ();

        // изменения последнего хода сессии (GET /api/session/{sid}/diff)
        diff_button = new Gtk.Button.from_icon_name ("document-edit-symbolic");
        diff_button.add_css_class ("flat");
        diff_button.tooltip_text = _("Изменения последнего хода (diff)");
        diff_button.clicked.connect (() => {
            service.show_turn_diff.begin ();
        });

        header.prepend (state_button);
        header.prepend (session_title_label);
        header.append (server_info_label);
        header.append (agent_button);
        header.append (diff_button);
        header.append (server_button);
        header.append (session_button);
        header.append (history_button);

        // строка статистики контекстного окна (между чатом и полем ввода):
        // мини-прогресс + текст «использовано / лимит (%, доступно …)»
        context_label = new Gtk.Label ("");
        context_label.xalign = 0;
        context_label.add_css_class ("dim-label");
        context_label.add_css_class ("caption");
        context_bar = new Gtk.ProgressBar ();
        context_bar.width_request = 90;
        context_bar.add_css_class ("compact-progress");
        context_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        context_box.margin_start = 6;
        context_box.margin_end = 6;
        context_box.append (context_bar);
        context_box.append (context_label);
        context_box.visible = false;

        // название сессии в шапке (пустая строка — placeholder, чтобы вёрстка
        // шапки не прыгала при удалении активной сессии)
        service.session_title_changed.connect ((title) => {
            if (title == "") {
                session_title_label.label = _("новый диалог");
                session_title_label.add_css_class ("dim-label");
                session_title_label.tooltip_text = "";
            } else {
                session_title_label.label = title;
                session_title_label.remove_css_class ("dim-label");
                session_title_label.tooltip_text = service.current_session_id;
            }
        });
        if (service.current_session_title != "") {
            session_title_label.label = service.current_session_title;
            session_title_label.remove_css_class ("dim-label");
            session_title_label.tooltip_text = service.current_session_id;
        }

        // --- чат и поле ввода ---
        var chat_view = new OpenCodeChatView (service.chat_model);
        chat_view.vexpand = true;

        prompt_input = new OpenCodePromptInput ();
        prompt_input.send_requested.connect ((text) => {
            if (text.has_prefix ("/")) {
                service.run_slash_command.begin (text);
            } else {
                service.send_prompt.begin (text);
            }
        });
        prompt_input.interrupt_requested.connect (() => {
            service.interrupt_current.begin ();
        });

        // «мяч на стороне пользователя»: опрос question или разрешение
        service.attention_changed.connect (() => {
            update_state (service.state);
        });

        // статистика контекста, режимы, источник для автодополнения команд
        service.context_stats_changed.connect (update_context_label);
        service.agents_changed.connect (() => {
            agent_button.label = service.agent_display ();
        });
        service.commands_changed.connect (() => {
            prompt_input.set_command_source (service.all_commands ());
        });
        prompt_input.set_command_source (service.all_commands ());
        update_context_label ();

        root.append (header);
        root.append (chat_view);
        root.append (prompt_input);
        // строка статистики контекстного окна — в самый низ панели
        root.append (context_box);

        child = root;

        install_css ();
        service.state_changed.connect (update_state);
        update_state (service.state);
    }

    public override Panel.Position initial_pos () {
        return new Panel.Position () { area = Panel.Area.END };
    }

    public override string panel_id () {
        return "OpenCodePanel";
    }

    // Фокус на поле промпта — используется при показе панели из экшена
    public void focus_prompt () {
        prompt_input.grab_focus ();
    }

    // -------------------------------------------------------------------
    // История сессий
    // -------------------------------------------------------------------

    private void clear_history_body () {
        var child = history_body.get_first_child ();
        while (child != null) {
            var next = child.get_next_sibling ();
            history_body.remove (child);
            child = next;
        }
        history_row_sids.clear ();
    }

    private async void populate_history () {
        clear_history_body ();

        var loading = new Gtk.Label (_("Загрузка сессий…"));
        loading.margin_top = 6;
        loading.margin_bottom = 6;
        loading.add_css_class ("dim-label");
        history_body.append (loading);

        var sessions = yield service.list_recent_sessions ();

        // пока грузили, по popover могли кликнуть повторно — перечитываем тело
        if (history_body.get_first_child () != loading) {
            return;
        }
        clear_history_body ();

        if (sessions.is_empty) {
            var empty = new Gtk.Label (_("Нет сессий для этого проекта"));
            empty.margin_top = 6;
            empty.margin_bottom = 6;
            empty.add_css_class ("dim-label");
            history_body.append (empty);
            return;
        }

        var list = new Gtk.ListBox ();
        list.add_css_class ("flat");
        list.row_activated.connect ((row) => {
            var sid = history_row_sids.get (row);
            if (sid == null) {
                return;
            }
            history_button.popover.popdown ();
            service.switch_session.begin (sid);
        });

        // группы: сначала сессии этого проекта, затем прочие (с пометкой и
        // каталогом — серверный листинг глобальный)
        list_holder = list;
        int shown_project = 0;
        int shown_other = 0;
        bool in_other_group = false;
        bool other_started = false;
        foreach (var s in sessions) {
            if (s.in_project) {
                if (shown_project >= 25) {
                    continue;
                }
                shown_project++;
            } else {
                if (!in_other_group) {
                    in_other_group = true;
                }
                if (!other_started && shown_other == 0) {
                    append_history_caption (_("Другие проекты"));
                    other_started = true;
                }
                if (shown_other >= 15) {
                    continue;
                }
                shown_other++;
            }

            var row = new Gtk.ListBoxRow ();
            var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);

            var title_text = s.title != "" ? s.title : _("без названия");
            if (s.sid == service.current_session_id) {
                title_text = "✓ " + title_text;
            }
            if (!s.in_project && s.location_dir != "") {
                title_text += "  [" + GLib.Path.get_basename (s.location_dir) + "]";
            }
            var title = new Gtk.Label (title_text);
            title.ellipsize = Pango.EllipsizeMode.END;
            title.max_width_chars = 36;
            title.hexpand = true;
            title.xalign = 0;
            if (!s.in_project) {
                title.add_css_class ("dim-label");
            }

            var when = new Gtk.Label ("");
            if (s.time_updated > 0) {
                // время от сервера — в миллисекундах
                var dt = new DateTime.from_unix_local (s.time_updated / 1000);
                when.label = dt != null ? dt.format ("%d.%m %H:%M") : "";
            }
            when.add_css_class ("dim-label");
            var tip = "";
            if (s.cost > 0) {
                tip = _("стоимость $%.4f").printf (s.cost);
            }
            if (!s.in_project && s.location_dir != "") {
                tip += (tip != "" ? "\n" : "") + s.location_dir;
            }
            if (tip != "") {
                when.tooltip_text = tip;
            }

            box.append (title);
            box.append (when);

            // удаление сессии прямо из попапа (с подтверждением)
            string sid_c = s.sid;
            string title_c = title_text;
            var del = new Gtk.Button.from_icon_name ("user-trash-symbolic");
            del.add_css_class ("flat");
            del.valign = Gtk.Align.CENTER;
            del.tooltip_text = _("Удалить сессию");
            del.clicked.connect (() => { confirm_session_delete (sid_c, title_c); });
            box.append (del);

            row.child = box;
            list.append (row);
            history_row_sids.set (row, s.sid);
        }

        var scroller = new Gtk.ScrolledWindow ();
        scroller.max_content_height = 420;
        scroller.propagate_natural_height = true;
        scroller.set_child (list);
        history_body.append (scroller);
    }

    // заголовок группы в списке сессий
    private void append_history_caption (string text) {
        var cap = new Gtk.Label (text);
        cap.xalign = 0;
        cap.add_css_class ("dim-label");
        cap.add_css_class ("caption-heading");
        cap.margin_top = 4;
        cap.margin_start = 2;
        if (list_holder == null) {
            return;
        }
        list_holder.append (cap);
    }

    private Gtk.ListBox? list_holder;

    // -------------------------------------------------------------------
    // Режимы (агенты) и контекстная строка
    // -------------------------------------------------------------------

    private void populate_agents () {
        var child = agent_pop_body.get_first_child ();
        while (child != null) {
            var next = child.get_next_sibling ();
            agent_pop_body.remove (child);
            child = next;
        }
        var agents = service.agents;
        if (agents.is_empty) {
            var lbl = new Gtk.Label (_("Режимы ещё не загружены"));
            lbl.add_css_class ("dim-label");
            agent_pop_body.append (lbl);
            return;
        }
        foreach (var a in agents) {
            var btn = new Gtk.Button ();
            btn.add_css_class ("flat");
            var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
            var name = new Gtk.Label (a.id == service.current_agent ? "✓ " + a.name : a.name);
            name.xalign = 0;
            box.append (name);
            if (a.description != "") {
                var desc = new Gtk.Label (a.description);
                desc.ellipsize = Pango.EllipsizeMode.END;
                desc.max_width_chars = 30;
                desc.add_css_class ("dim-label");
                box.append (desc);
            }
            btn.set_child (box);
            unowned string aid = a.id;
            btn.clicked.connect (() => {
                agent_popover.popdown ();
                service.set_agent.begin (aid);
            });
            agent_pop_body.append (btn);
        }
    }

    private void update_context_label () {
        if (service.context_used <= 0 && service.context_limit <= 0) {
            context_box.visible = false;
            return;
        }
        double frac = 0.0;
        var s = _("Контекст") + ": " + format_token_count (service.context_used);
        if (service.context_limit > 0) {
            int pct = (int) (service.context_used * 100 / service.context_limit);
            int64 free = service.context_limit - service.context_used;
            frac = (double) service.context_used / (double) service.context_limit;
            s += " / " + format_token_count (service.context_limit);
            s += " (%d%%, ".printf (pct);
            s += free >= 0 ? _("доступно ") + format_token_count (free)
                           : _("превышение ") + format_token_count (-free);
            s += ")";
        } else {
            s += " / " + _("лимит неизвестен");
        }
        s += " · " + _("всего за сессию") + ": " + format_token_count (service.session_tok_total);
        s += " · " + _("стоимость") + " $%.4f".printf (service.session_cost);
        context_label.label = s;
        context_bar.fraction = frac < 0.0 ? 0.0 : (frac > 1.0 ? 1.0 : frac);
        if (frac >= 0.9) {
            context_bar.add_css_class ("error-bar");
        } else if (frac >= 0.7) {
            context_bar.add_css_class ("warning-bar");
        } else {
            context_bar.remove_css_class ("error-bar");
            context_bar.remove_css_class ("warning-bar");
        }
        var tip = _("последний шаг модели — вход: %lld, кэш: %lld, размышл: %lld, выход: %lld").printf (
            service.tok_input, service.tok_cache_read, service.tok_reasoning, service.tok_output);
        tip += "\n" + _("размер окна = вход + кэш-чтение + рассуждение последнего шага;");
        tip += " " + _("лимит — из конфига модели");
        context_label.tooltip_text = tip;
        context_box.visible = true;
    }

    private static string format_token_count (int64 n) {
        if (n >= 1000000) {
            return "%.1fM".printf (n / 1000000.0);
        }
        if (n >= 1000) {
            return "%.1fk".printf (n / 1000.0);
        }
        return "%lld".printf (n);
    }

    // -------------------------------------------------------------------

    private void update_state (OpenCodeState state) {
        // наблюдаемость для диагностики «шапка не обновилась»: видно, что
        // обработчик панели отработал именно в момент перехода
        oc_logger.debug ("OPENCODE", "Шапка: перерисовка состояния (%s, ждёт ответ: %s)".printf(
            state_label (state), service.awaiting_user ? "да" : "нет"));
        // классы состояния сбрасываем и навешиваем заново по состоянию
        session_title_label.remove_css_class ("ocst-busy");
        session_title_label.remove_css_class ("ocst-wait");
        session_title_label.remove_css_class ("ocst-err");
        state_button.remove_css_class ("ocst-wait");
        state_button.remove_css_class ("ocst-err");

        update_server_info (state);
        // diff доступен, есть сессия и живой эндпоинт (OFF/FAILED — нечего диффить)
        diff_button.sensitive = (state == OpenCodeState.CONNECTED ||
            state == OpenCodeState.BUSY) && service.current_session_id != "";

        switch (state) {
        case OpenCodeState.OFF:
            server_button.label = _("Запустить");
            server_button.sensitive = true;
            set_state_indicator (false, "network-offline-symbolic");
            state_button.sensitive = false;
            state_button.tooltip_text = _("Сервер OpenCode остановлен");
            break;
        case OpenCodeState.STARTING:
            server_button.label = _("Остановить");
            server_button.sensitive = true;
            set_state_indicator (true, null);
            state_button.sensitive = false;
            state_button.tooltip_text = _("Запуск сервера…");
            break;
        case OpenCodeState.CONNECTED:
            server_button.label = _("Остановить");
            server_button.sensitive = true;
            state_button.sensitive = false;
            if (service.awaiting_user) {
                // вопрос от модели (form) или незакрытое разрешение — сигнал
                // заметный, иначе карточка может уехать за край экрана
                set_state_indicator (false, "dialog-warning-symbolic");
                state_button.add_css_class ("ocst-wait");
                state_button.tooltip_text = _("⌛ Ждёт твой ответ: вопрос модели или разрешение");
                session_title_label.add_css_class ("ocst-wait");
            } else {
                set_state_indicator (false, "object-select-symbolic");
                state_button.tooltip_text = _("Готово");
            }
            break;
        case OpenCodeState.BUSY:
            server_button.label = _("Остановить");
            server_button.sensitive = false;
            set_state_indicator (true, null);
            state_button.sensitive = true;
            state_button.tooltip_text = _("Выполняется… Клик — прервать");
            session_title_label.add_css_class ("ocst-busy");
            break;
        case OpenCodeState.FAILED:
            server_button.label = _("Повторить запуск");
            server_button.sensitive = true;
            set_state_indicator (false, "dialog-error-symbolic");
            state_button.add_css_class ("ocst-err");
            state_button.sensitive = false;
            state_button.tooltip_text = _("Сервер OpenCode недоступен");
            session_title_label.add_css_class ("ocst-err");
            break;
        }
        prompt_input.busy = (state == OpenCodeState.BUSY);
    }

    // метка эндпоинта в шапке: «общий сервис 2.4.5» или «serve 2.4.5» — при
    // общей сессии важно видеть, что чат идёт через фоновый сервис (его видят
    // TUI/CLI), а не через выделенный serve на окно
    private void update_server_info (OpenCodeState state) {
        if (state == OpenCodeState.OFF) {
            server_info_label.visible = false;
            return;
        }
        string ver = service.server_version_display;
        string mode = service.shared_endpoint ? _("общий сервис") : _("serve");
        server_info_label.label = ver != "" ? "%s %s".printf (mode, ver) : mode;
        server_info_label.tooltip_text = _("Эндпоинт OpenCode: %s\nадрес: %s").printf (
            service.shared_endpoint
                ? _("общий фоновый сервис (сессии видны из TUI/CLI)")
                : _("выделенный opencode serve (только это окно)"),
            service.server_endpoint_display);
        server_info_label.visible = true;
    }

    // переключение вида индикатора: спиннер (что-то выполняется) либо иконка
    private void set_state_indicator (bool spinning, string? icon) {
        state_spinner.spinning = spinning;
        state_spinner.visible = spinning;
        if (icon != null && icon != "") {
            state_image.icon_name = icon;
            state_image.visible = true;
        } else {
            state_image.visible = false;
        }
    }

    // человекочитаемое имя состояния для DEBUG-строк шапки
    private static string state_label (OpenCodeState state) {
        switch (state) {
        case OpenCodeState.OFF:
            return "выключен";
        case OpenCodeState.STARTING:
            return "запуск";
        case OpenCodeState.CONNECTED:
            return "подключён";
        case OpenCodeState.BUSY:
            return "выполняется";
        default:
            return "ошибка";
        }
    }

    // клик по спиннеру во время выполнения — прерывание с подтверждением
    private void confirm_interrupt () {
        if (service.state != OpenCodeState.BUSY) {
            return;
        }
        var win = get_root () as Gtk.Window;
        var what = service.current_session_title != ""
            ? service.current_session_title : service.current_session_id;
        var dialog = new Adw.MessageDialog (
            win, _("Прервать выполнение?"),
            _("Обмен с моделью в сессии «%s» будет остановлен, ответ не досчитается.").printf (what));
        dialog.add_response ("cancel", _("Отмена"));
        dialog.add_response ("stop", _("Прервать"));
        dialog.set_response_appearance ("stop", Adw.ResponseAppearance.DESTRUCTIVE);
        dialog.default_response = "cancel";
        dialog.close_response = "cancel";
        dialog.response.connect ((response) => {
            if (response == "stop") {
                service.interrupt_current.begin ();
            }
            dialog.destroy ();
        });
        dialog.present ();
    }

    // удаление сессии из попапа — тоже с подтверждением (историю не вернуть)
    private void confirm_session_delete (string sid, string title) {
        var win = get_root () as Gtk.Window;
        var dialog = new Adw.MessageDialog (
            win, _("Удалить сессию?"),
            _("Сессия «%s» и вся её история будут удалены безвозвратно.").printf (title));
        dialog.add_response ("cancel", _("Отмена"));
        dialog.add_response ("delete", _("Удалить"));
        dialog.set_response_appearance ("delete", Adw.ResponseAppearance.DESTRUCTIVE);
        dialog.default_response = "cancel";
        dialog.close_response = "cancel";
        dialog.response.connect ((response) => {
            if (response == "delete") {
                service.delete_session.begin (sid, () => { populate_history.begin (); });
            }
            dialog.destroy ();
        });
        dialog.present ();
    }

    private static void install_css () {
        if (css_installed) {
            return;
        }
        css_installed = true;

        var provider = new Gtk.CssProvider ();
        /* GTK4 требует перед открывающей скобкой функции не ставить пробел:
           alpha (@x, 0.3) парсер отбрасывает вместе с правилом (молча, только
           warning в логе) — поэтому подложки карточек раньше не появлялись */
        provider.load_from_string ("""
            .opencode-panel .chat-bubble {
                border-radius: 10px;
                padding: 8px 10px;
            }
            .opencode-panel .chat-user-bubble {
                background-color: alpha(@accent_bg_color, 0.28);
            }
            /* текст, введённый не в этом окне (TUI/CLI/другое окно iide) */
            .opencode-panel .chat-user-external {
                opacity: 0.75;
            }
            /* кнопка «открыть файл вызова в редакторе» у tool-карточки */
            .opencode-panel .chat-tool-open {
                opacity: 0.55;
                min-height: 0;
                min-width: 0;
                padding: 2px 6px;
            }
            .opencode-panel .chat-tool-open:hover {
                opacity: 1;
            }
            /* unified diff: добавления/удаления/ханки — цвета темы, чтобы
               читались и в светлой, и в тёмной схеме */
            .opencode-panel .chat-diff-add {
                color: @success_color;
                background-color: alpha(@success_color, 0.10);
            }
            .opencode-panel .chat-diff-del {
                color: @destructive_color;
                background-color: alpha(@destructive_color, 0.10);
            }
            .opencode-panel .chat-diff-hunk {
                color: @accent_color;
            }
            .opencode-panel .chat-diff-head {
                opacity: 0.7;
            }
            .opencode-panel .chat-assistant-bubble {
                background-color: alpha(@card_bg_color, 0.6);
                border: 1px solid alpha(@card_bg_color, 0.9);
            }
            .opencode-panel .chat-tool-details {
                font-size: 0.85em;
            }
            .opencode-panel .chat-tool-error > label:first-child {
                color: @error_color;
            }
            .opencode-panel .chat-permission {
                border: 1px solid alpha(@warning_color, 0.5);
                border-radius: 8px;
                padding: 8px 10px;
            }
            .opencode-panel .chat-form {
                border: 1px solid alpha(@accent_color, 0.55);
            }
            /* Thinking-карточка: заголовок приглушён, тело — курсивом */
            .opencode-panel .chat-thinking > button > label {
                color: alpha(@window_fg_color, 0.7);
            }
            .opencode-panel label.chat-reasoning-text {
                color: alpha(@window_fg_color, 0.65);
                font-style: italic;
                font-size: 0.92em;
            }
            /* шапка: название сессии акцентировано, цвет — по состоянию */
            .opencode-panel label.session-title {
                font-weight: bold;
            }
            .opencode-panel label.ocst-busy {
                color: @accent_color;
            }
            .opencode-panel label.ocst-wait {
                color: @warning_color;
            }
            .opencode-panel label.ocst-err {
                color: @error_color;
            }
            .opencode-panel button.state-indicator.ocst-wait image {
                color: @warning_color;
            }
            .opencode-panel button.state-indicator.ocst-err image {
                color: @error_color;
            }
            .opencode-panel button.state-indicator spinner {
                color: @accent_color;
            }
            .opencode-panel .chat-md-code {
                font-family: monospace;
                background-color: alpha(@accent_color, 0.08);
                border: 1px solid alpha(@accent_color, 0.16);
                border-radius: 6px;
                padding: 6px 8px;
            }
            .opencode-panel progressbar.compact-progress {
                margin-top: 4px;
                margin-bottom: 4px;
            }
            .opencode-panel progressbar.compact-progress progress {
                min-height: 4px;
                border-radius: 3px;
            }
            .opencode-panel progressbar.compact-progress trough {
                min-height: 4px;
                border-radius: 3px;
            }
        """);
        add_provider_to_display_for_opencode (
            Gdk.Display.get_default (),
            provider,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );
    }
}