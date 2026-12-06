/*
 * Список айтемов чата на GtkListView с виртуализацией и «Console-паттерном»
 * обновления (как в GNOME Console): bind привязывает строку к айтему один раз
 * и навешивает на айтем обработчик content_changed, который пересобирает
 * содержимое СЛОТА на месте; unbind обработчик снимает. Наивный путь через
 * items_changed(pos,1,1) здесь не работает: в нашей сборке GTK он не
 * перевыпускает bind (проверено стендом) — стримящиеся ответы оставались
 * пустыми. Стенд же подтвердил, что мутация bound-виджетов видна мгновенно,
 * а число привязанных строк ограничено окном просмотра (~200) при любом
 * размере истории.
 * Наследоваться от Gtk.ScrolledWindow в GTK4 нельзя, скролл — композиция
 * внутри Gtk.Box.
 */

// привязка слота к айтему на время bind
private class Iide.ChatSlotCtx : GLib.Object {
    public unowned Gtk.Box slot;
    public weak ChatItemBase item;
    public ulong handler_id;
}

public class Iide.OpenCodeChatView : Gtk.Box {
    private weak OpenCodeChatModel model;
    private Gtk.ScrolledWindow scroller;
    private Gee.HashMap<unowned Gtk.ListItem, ChatSlotCtx> slots;
    private bool follow_bottom = true;
    // принудительная прокрутка в конец (смена сессии/открытие проекта):
    // pending + счётчик попыток для таймера force_bottom
    private bool force_bottom_pending = false;
    private int force_tries = 0;

    public OpenCodeChatView (OpenCodeChatModel model) {
        this.model = model;
        this.slots = new Gee.HashMap<unowned Gtk.ListItem, ChatSlotCtx> ();
        this.set_orientation (Gtk.Orientation.VERTICAL);
        this.set_spacing (0);

        this.scroller = new Gtk.ScrolledWindow ();
        this.scroller.hscrollbar_policy = Gtk.PolicyType.NEVER;
        // hscrollbar_policy=NEVER означает, что горизонтального скролла нет и
        // минимальная ширина содержимого транслируется вверх по иерархии:
        // одна нерасщепляемая строка (длинный путь в diff-заголовке,
        // однострочная заметка про пустой diff) раздувала минимальную ширину
        // панели и ломала раскладку доков — чат схлопывался по высоте.
        // Лечится переносом/усечением в самих строках (make_meta_row,
        // make_note_label, заголовок diff-карточки, ellipsize у строк патча),
        // тут лишь нижняя граница, чтобы чат не исчезал совсем
        this.scroller.min_content_width = 200;
        this.scroller.vexpand = true;
        this.scroller.can_focus = true;
        this.append (scroller);

        var selection = new Gtk.NoSelection (model.items);
        scroller.set_child (new Gtk.ListView (selection, make_factory ()));

        // добавление/удаление строк обрабатывает сам ListView; нам нужен только автоскролл
        model.items.items_changed.connect ((position, removed, added) => {
            scroll_to_bottom_if_near ();
        });
        model.stream_refreshed.connect (scroll_to_bottom_if_near);

        // смена сессии: список заменён целиком — независимо от того, куда
        // смотрели в прошлой сессии, показываем конец истории
        model.history_replaced.connect (force_bottom);

        // пользователь ушёл от нижнего края — перестаём мешать чтению
        scroller.vadjustment.value_changed.connect (() => {
            var adj = scroller.vadjustment;
            follow_bottom = adj.upper - adj.value - adj.page_size < 60;
            if (!follow_bottom) {
                force_bottom_pending = false;
            }
        });

        if (model.items.n_items > 0) {
            // начальное состояние при открытии проекта: прокрутить в конец.
            // Одиночный Idle не годится — вьюха ещё не разложена (adj=0),
            // нужны короткие повторные попытки до реальных размеров
            force_bottom ();
        }
    }

    // -------------------------------------------------------------------
    // Фабрика строк
    // -------------------------------------------------------------------

    private Gtk.SignalListItemFactory make_factory () {
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((o) => {
            var list_item = o as Gtk.ListItem;
            if (list_item != null) {
                list_item.set_child (new Gtk.Box (Gtk.Orientation.VERTICAL, 4));
            }
        });
        factory.bind.connect ((o) => {
            var list_item = o as Gtk.ListItem;
            var slot = list_item != null ? list_item.get_child () as Gtk.Box : null;
            var it = list_item != null ? list_item.get_item () as ChatItemBase : null;
            if (slot == null || it == null) {
                return;
            }
            unowned Gtk.Box uslot = slot;
            unowned ChatItemBase uitem = it;
            slot.append (build_row (it));

            var ctx = new ChatSlotCtx ();
            ctx.slot = uslot;
            ctx.item = uitem;
            // содержимое айтема поменялось (стриминг) — пересобираем слот
            ctx.handler_id = it.content_changed.connect (() => {
                clear_slot (ctx.slot);
                ctx.slot.append (build_row (ctx.item));
            });
            slots[list_item] = ctx;
        });
        factory.unbind.connect ((o) => {
            var list_item = o as Gtk.ListItem;
            if (list_item == null) {
                return;
            }
            var ctx = slots[list_item];
            if (ctx == null) {
                return;
            }
            // сначала снимаем обработчик — слот может пересобираться только пока привязан
            ctx.item.disconnect (ctx.handler_id);
            clear_slot (ctx.slot);
            slots.unset (list_item);
        });
        return factory;
    }

    private static void clear_slot (Gtk.Box slot) {
        var c = slot.get_first_child ();
        while (c != null) {
            var next = c.get_next_sibling ();
            slot.remove (c);
            c = next;
        }
    }

    private Gtk.Widget build_row (GLib.Object it) {
        var user_item = it as ChatUserItem;
        var text_item = it as ChatTextItem;
        var reasoning_item = it as ChatReasoningItem;
        var tool_item = it as ChatToolItem;
        var diff_item = it as ChatDiffItem;
        var perm_item = it as ChatPermissionItem;
        var form_item = it as ChatFormItem;
        var status_item = it as ChatStatusItem;
        var usage_item = it as ChatUsageItem;

        if (user_item != null) {
            return make_user_row (user_item);
        } else if (diff_item != null) {
            return make_diff_row (diff_item);
        } else if (reasoning_item != null) {
            return make_thinking_row (reasoning_item);
        } else if (text_item != null) {
            // пустой айтем до первого дельта — с многоточием, чтобы строка
            // была видна сразу при session.text.started
            var text = text_item.text == "" ? "…" : text_item.text;
            return make_md_bubble (text);
        } else if (tool_item != null) {
            return make_tool_row (tool_item);
        } else if (perm_item != null) {
            return make_permission_row (perm_item);
        } else if (form_item != null) {
            return make_form_row (form_item);
        } else if (usage_item != null) {
            return make_meta_row (usage_item.formatted ());
        } else if (status_item != null) {
            return make_meta_row (status_item.label);
        }
        // неизвестный тип айтема — не роняем интерфейс
        return new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
    }

    private Gtk.Widget make_meta_row (string text) {
        var label = new Gtk.Label (text);
        label.add_css_class ("chat-meta");
        label.add_css_class ("dim-label");
        label.xalign = 0;
        // перенос обязателен: hscrollpolicy=NEVER, и однострочная заметка
        // (например «Контекст сжат…» или текст про пустой diff) тянула
        // минимальную ширину панели вверх и ломала раскладку доков
        label.wrap = true;
        label.wrap_mode = Pango.WrapMode.WORD_CHAR;
        label.max_width_chars = 90;
        label.hexpand = true;
        return label;
    }

    // Thinking-карточка в стиле TUI opencode: сворачиваемый expander,
    // заголовок Thinking… (пока идёт, раскрыт) / Thought for Ns (свёрнут)
    private Gtk.Widget make_thinking_row (ChatReasoningItem it) {
        var head = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        if (it.running) {
            var sp = new Gtk.Spinner ();
            sp.spinning = true;
            head.append (sp);
            var live = new Gtk.Label (_("Thinking…"));
            live.add_css_class ("dim-label");
            head.append (live);
        } else if (it.duration_ms > 0) {
            var done = new Gtk.Label (("Thought %.1fs").printf (it.duration_ms / 1000.0));
            done.add_css_class ("dim-label");
            head.append (done);
        } else {
            var done = new Gtk.Label ("Thought");
            done.add_css_class ("dim-label");
            head.append (done);
        }

        var body = new Gtk.Label (it.text == "" ? "…" : it.text);
        body.wrap = true;
        body.wrap_mode = Pango.WrapMode.WORD_CHAR;
        body.selectable = true;
        body.xalign = 0;
        body.yalign = 0;
        body.max_width_chars = 100;
        body.margin_top = 4;
        body.add_css_class ("chat-reasoning-text");

        var expander = new Gtk.Expander (null); // в vapi 0.56 конструктор с обязательным label
        unowned Gtk.Box head_ref = head;
        expander.set_label_widget (head_ref);
        expander.set_child (body);
        expander.expanded = it.running;   // во время размышления открыто, после — цитата
        expander.add_css_class ("chat-thinking");

        var wrap = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        wrap.halign = Gtk.Align.START;
        wrap.append (expander);
        return wrap;
    }

    // -------------------------------------------------------------------
    // Кусочки разметки
    // -------------------------------------------------------------------

    // пузырёк пользователя: свои тексты — просто пузырёк справа; внешние
    // (TUI/CLI/другое окно) — приглушённый, с подписью «из другого клиента»
    private Gtk.Widget make_user_row (ChatUserItem item) {
        var bubble = make_bubble (item.text, "chat-user-bubble", Gtk.Align.END);
        if (item.attach == "" && !item.external) {
            return bubble;
        }
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
        box.halign = Gtk.Align.END;
        if (item.external) {
            bubble.add_css_class ("chat-user-external");
            var caption = new Gtk.Label (_("из другого клиента"));
            caption.add_css_class ("chat-meta");
            caption.add_css_class ("dim-label");
            caption.xalign = 1;
            box.append (caption);
        }
        box.append (bubble);
        if (item.attach != "") {
            // что именно уехало во вложении (файл и диапазон строк) — иначе
            // промпт контекстного экшена выглядит как просьба «ни о чём»
            var att = new Gtk.Label (item.attach);
            att.add_css_class ("chat-meta");
            att.add_css_class ("dim-label");
            att.xalign = 1;
            // перенос обязателен: pitfall 209b07b (hscrollbar NEVER → min width)
            att.wrap = true;
            att.wrap_mode = Pango.WrapMode.WORD_CHAR;
            att.max_width_chars = 60;
            box.append (att);
        }
        return box;
    }

    private Gtk.Widget make_bubble (string text, string css_class, Gtk.Align align) {        var label = new Gtk.Label (text);
        label.wrap = true;
        label.xalign = 0;
        label.yalign = 0;
        label.selectable = true;
        label.max_width_chars = 42;
        label.add_css_class ("chat-bubble");
        label.add_css_class (css_class);

        var wrapper = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        wrapper.halign = align;
        wrapper.append (label);
        return wrapper;
    }

    // Markdown-пузырь ответа ассистента: блоки (абзац/код/заголовок/линия)
    // отдельными лейблами, инлайн-стили через Pango markup
    private Gtk.Widget make_md_bubble (string text) {
        var wrapper = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        wrapper.add_css_class ("chat-bubble");
        wrapper.add_css_class ("chat-assistant-bubble");
        wrapper.halign = Gtk.Align.START;

        var blocks = Markdown.parse (text);
        if (blocks.is_empty) {
            var lbl = new Gtk.Label ("…");
            lbl.xalign = 0;
            wrapper.append (lbl);
            return wrapper;
        }
        foreach (var b in blocks) {
            if (b.is_rule) {
                var sep = new Gtk.Label ("————————————");
                sep.add_css_class ("dim-label");
                sep.xalign = 0;
                wrapper.append (sep);
                continue;
            }
            if (b.is_code) {
                var lbl = new Gtk.Label (b.text);
                lbl.wrap = true;
                lbl.wrap_mode = Pango.WrapMode.CHAR;
                lbl.selectable = true;
                lbl.xalign = 0;
                lbl.yalign = 0;
                lbl.max_width_chars = 100;
                lbl.add_css_class ("chat-md-code");
                wrapper.append (lbl);
                continue;
            }
            var lbl = new Gtk.Label ("");
            var inline = Markdown.inline_markup (b.text);
            lbl.set_markup (b.heading > 0 ? Markdown.heading_markup (b.heading, inline) : inline);
            lbl.wrap = true;
            lbl.selectable = true;
            lbl.xalign = 0;
            lbl.yalign = 0;
            lbl.max_width_chars = 42;
            wrapper.append (lbl);
        }
        return wrapper;
    }

    private Gtk.Widget make_tool_row (ChatToolItem item) {
        string state_label;
        switch (item.state) {
        case "success":
            state_label = _("успешно");
            break;
        case "error":
            state_label = _("ошибка");
            break;
        case "running":
            state_label = _("выполняется…");
            break;
        default:
            // состояния из истории (replay) могут быть иными — показываем как есть
            state_label = item.state;
            break;
        }
        var title = item.title;
        if (item.state != "success") {
            title += " · " + state_label;
        }
        if (item.diff_add > 0 || item.diff_del > 0) {
            title += " · +%d/−%d".printf (item.diff_add, item.diff_del);
        }

        var expander = new Gtk.Expander ("⚙ " + title);
        if (item.state == "error") {
            expander.add_css_class ("chat-tool-error");
        }

        // Развёрнутый вид: читаемые аргументы/результат/ошибка с настоящими
        // переносами, естественная высота (без внутреннего скролла).
        // Сырой кадр события — только если вразумительного вывода нет.
        var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        if (item.input_text != "") {
            content.append (make_io_block (_("Аргументы"), item.input_text, true));
        }
        if (item.message != "") {
            content.append (make_io_block (_("Ошибка"), item.message, false));
        }
        if (item.output_text != "") {
            content.append (make_io_block (_("Результат"), item.output_text, false));
        }
        if (item.input_text == "" && item.output_text == "" && item.message == "") {
            content.append (make_io_block ("RAW", item.details == "" ? "—" : item.details, true));
        }
        if (item.diff_text != "") {
            var head = new Gtk.Label (_("Изменения +%d/−%d").printf (item.diff_add, item.diff_del));
            head.xalign = 0;
            head.add_css_class ("dim-label");
            content.append (head);
            content.append (make_diff_view (item.diff_text));
            if (item.diff_more) {
                content.append (make_note_label (_("сервер урезал патч вызова")));
            }
        }
        expander.set_child (content);

        // M4: клик по файлу вызова — открываем его в редакторе. Кнопка рядом с
        // экспандером, а не внутри заголовка: клик по заголовку и так тудуш
        // (раскрытие), два действия на одно нажатие запутали бы
        return with_open_button (expander, item.file_path);
    }

    // карточка изменения файла из GET /api/session/{sid}/diff
    private Gtk.Widget make_diff_row (ChatDiffItem item) {
        string mark = "?";
        switch (item.status) {
        case "added":
            mark = "＋";
            break;
        case "deleted":
            mark = "－";
            break;
        case "modified":
            mark = "±";
            break;
        }
        var expander = new Gtk.Expander ("🗕");
        // заголовок: короткий значок+счётчики и путь с усечением в начале
        // (виден хвост имени). set_label_widget полностью заменяет надпись
        // экспандера, поэтому в ней должно быть всё, что мы показываем
        var title_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        var badge = new Gtk.Label ("+%d/−%d".printf (item.additions, item.deletions));
        badge.add_css_class ("chat-diff-badge");
        title_box.append (badge);
        var title = new Gtk.Label (item.file);
        title.ellipsize = Pango.EllipsizeMode.START;
        title.max_width_chars = 40;
        title.width_chars = 24;
        title.xalign = 0;
        title.hexpand = true;
        title.add_css_class ("dim-label");
        title_box.append (title);
        expander.set_label_widget (title_box);

        var content = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        var where = new Gtk.Label (item.abs_path != "" ? item.abs_path : item.file);
        where.xalign = 0;
        where.selectable = true;
        where.ellipsize = Pango.EllipsizeMode.MIDDLE;
        where.max_width_chars = 90;
        where.hexpand = true;
        where.add_css_class ("dim-label");
        where.add_css_class ("caption");
        content.append (where);
        if (item.more) {
            content.append (make_note_label (_("сервер урезал патч (полный — в самом diff-эндпоинте без context)")));
        }
        content.append (make_diff_view (item.patch));
        expander.set_child (content);
        return with_open_button (expander, item.abs_path);
    }

    // unified diff → строки с подсветкой (css-классы чат-панели). Строки не
    // переносятся: в diff перенос ломает выравнивание, длинные — под обрезку
    private Gtk.Widget make_diff_view (string patch, int max_lines = 400) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 0);
        var lines = patch.split ("\n");
        int n = 0;
        foreach (var line in lines) {
            if (n >= max_lines) {
                box.append (make_note_label(
                    _("… ещё %d строк патча").printf (lines.length - n)));
                break;
            }
            var lbl = new Gtk.Label (line == "" ? " " : line);
            lbl.xalign = 0;
            lbl.yalign = 0;
            lbl.selectable = true;
            lbl.ellipsize = Pango.EllipsizeMode.END;
            lbl.max_width_chars = 110;
            lbl.hexpand = true;
            lbl.add_css_class ("chat-md-code");
            if (line.has_prefix ("+++") || line.has_prefix ("---") || line.has_prefix ("Index:")) {
                lbl.add_css_class ("chat-diff-head");
            } else if (line.has_prefix ("@@")) {
                lbl.add_css_class ("chat-diff-hunk");
            } else if (line.has_prefix ("+")) {
                lbl.add_css_class ("chat-diff-add");
            } else if (line.has_prefix ("-")) {
                lbl.add_css_class ("chat-diff-del");
            }
            box.append (lbl);
            n++;
        }
        return box;
    }

    private Gtk.Widget make_note_label (string text) {
        var lbl = new Gtk.Label (text);
        lbl.xalign = 0;
        lbl.wrap = true;
        lbl.wrap_mode = Pango.WrapMode.WORD_CHAR;
        lbl.max_width_chars = 90;
        lbl.hexpand = true;
        lbl.add_css_class ("dim-label");
        lbl.add_css_class ("caption");
        return lbl;
    }

    // ряд «карточка + кнопка открыть файл»; без опознанного пути — просто
    // карточка (кнопка вела бы в пустоту)
    private Gtk.Widget with_open_button (Gtk.Widget body, string path) {
        if (path == "") {
            return body;
        }
        body.hexpand = true;
        var row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        row.append (body);
        var open_btn = new Gtk.Button.from_icon_name ("document-open-symbolic");
        open_btn.add_css_class ("flat");
        open_btn.add_css_class ("chat-tool-open");
        open_btn.valign = Gtk.Align.CENTER;
        open_btn.tooltip_text = _("Открыть в редакторе: %s").printf (path);
        open_btn.clicked.connect (() => { model.open_file_path (path); });
        row.append (open_btn);
        return row;
    }

    private Gtk.Widget make_io_block (string title, string text, bool mono) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
        var head = new Gtk.Label (title);
        head.xalign = 0;
        head.add_css_class ("dim-label");
        var lbl = new Gtk.Label (text);
        lbl.wrap = true;
        lbl.wrap_mode = Pango.WrapMode.CHAR;
        lbl.selectable = true;
        lbl.xalign = 0;
        lbl.yalign = 0;
        lbl.max_width_chars = 100;
        if (mono) {
            lbl.add_css_class ("chat-md-code");
        }
        box.append (head);
        box.append (lbl);
        return box;
    }

    private Gtk.Widget make_permission_row (ChatPermissionItem item) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        box.add_css_class ("chat-permission");

        var head_text = "🔐 " + item.action;
        if (item.resources != "") {
            head_text += ": " + item.resources;
        }
        var head = new Gtk.Label (head_text);
        head.wrap = true;
        head.xalign = 0;
        head.selectable = true;
        head.add_css_class ("title-4");
        box.append (head);

        if (item.message != "") {
            var msg = new Gtk.Label (item.message);
            msg.wrap = true;
            msg.xalign = 0;
            msg.selectable = true;
            msg.add_css_class ("dim-label");
            box.append (msg);
        }

        if (item.state == "pending" || item.state == "failed") {
            var buttons = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
            var once = new Gtk.Button.with_label (_("Однократно"));
            var always = new Gtk.Button.with_label (_("Всегда"));
            always.add_css_class ("suggested-action");
            var reject = new Gtk.Button.with_label (_("Отклонить"));
            reject.add_css_class ("destructive-action");
            once.clicked.connect (() => model.permission_reply_requested (item.request_id, "once"));
            always.clicked.connect (() => model.permission_reply_requested (item.request_id, "always"));
            reject.clicked.connect (() => model.permission_reply_requested (item.request_id, "reject"));
            buttons.append (once);
            buttons.append (always);
            buttons.append (reject);
            box.append (buttons);
            if (item.state == "failed") {
                var err = new Gtk.Label (_("Отправка ответа не удалась — попробуйте снова"));
                err.xalign = 0;
                err.add_css_class ("dim-label");
                box.append (err);
            }
        } else if (item.state == "sent") {
            var sent = new Gtk.Label (_("Ответ отправлен"));
            sent.xalign = 0;
            sent.add_css_class ("dim-label");
            box.append (sent);
        }

        return box;
    }

    // Форма-опрос (вопрос инструмента question): заголовок, поля с вариантами,
    // свой вариант, кнопка ответа (одна на форму) и отмена. После ответа —
    // свёрнутая строка с результатом
    private Gtk.Widget make_form_row (ChatFormItem item) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 8);
        box.add_css_class ("chat-permission");
        box.add_css_class ("chat-form");

        string icon = "";
        if (item.state == "answered") {
            icon = "✅ ";
        } else if (item.state == "cancelled") {
            icon = "🚫 ";
        } else {
            icon = "❓ ";
        }
        var head = new Gtk.Label (icon + item.title);
        head.wrap = true;
        head.xalign = 0;
        head.selectable = true;
        head.add_css_class ("title-4");
        box.append (head);

        if (item.state == "answered" || item.state == "cancelled") {
            var res = new Gtk.Label (item.answer_summary != "" ? item.answer_summary
                                                               : (item.state == "answered"
                                                                  ? _("Отвечено") : _("Отменено")));
            res.wrap = true;
            res.xalign = 0;
            res.selectable = true;
            res.add_css_class ("dim-label");
            box.append (res);
            return box;
        }

        var submit = new Gtk.Button.with_label (_("Ответить"));
        submit.add_css_class ("suggested-action");

        foreach (var f in item.form.fields) {
            box.append (make_form_field (item, f, submit));
        }

        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        submit.sensitive = item.all_required_filled () && item.state == "pending";
        submit.clicked.connect (() => {
            model.form_reply_requested (item.fid, item.answer_json ());
        });
        var skip = new Gtk.Button.with_label (_("Отклонить"));
        skip.add_css_class ("flat");
        skip.clicked.connect (() => {
            model.form_cancel_requested (item.fid);
        });
        actions.append (submit);
        actions.append (skip);
        box.append (actions);

        if (item.state == "sent") {
            var sent = new Gtk.Label (_("Ответ отправлен…"));
            sent.xalign = 0;
            sent.add_css_class ("dim-label");
            box.append (sent);
        } else if (item.state == "failed") {
            var err = new Gtk.Label (_("Отправка ответа не удалась — попробуйте снова"));
            err.xalign = 0;
            err.add_css_class ("dim-label");
            box.append (err);
        }
        return box;
    }

    private Gtk.Widget make_form_field (ChatFormItem item, OpenCodeFormField f,
                                        Gtk.Button submit) {
        var box = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);

        var qtext = f.title != "" ? f.title : f.description;
        if (qtext != "") {
            var q = new Gtk.Label (qtext);
            q.wrap = true;
            q.xalign = 0;
            q.selectable = true;
            box.append (q);
        }
        if (f.title != "" && f.description != "" && f.description != f.title) {
            var d = new Gtk.Label (f.description);
            d.wrap = true;
            d.xalign = 0;
            d.selectable = true;
            d.add_css_class ("dim-label");
            box.append (d);
        }

        if (!f.options.is_empty && f.field_type != "boolean") {
            var flow = new Gtk.FlowBox ();
            flow.selection_mode = Gtk.SelectionMode.NONE;
            flow.max_children_per_line = 3;
            flow.column_spacing = 6;
            flow.row_spacing = 4;
            foreach (var opt in f.options) {
                var btn = new Gtk.Button.with_label (opt.label != "" ? opt.label : opt.value);
                btn.add_css_class (item.is_picked (f.key, opt.value)
                                   ? "suggested-action" : "flat");
                if (opt.description != "") {
                    btn.tooltip_text = opt.description;
                }
                btn.clicked.connect (() => {
                    item.pick (f, opt.value);
                });
                flow.append (btn);
            }
            box.append (flow);
        } else if (f.field_type == "boolean") {
            var yes_no = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
            var yes = new Gtk.Button.with_label (_("Да"));
            var no = new Gtk.Button.with_label (_("Нет"));
            yes.add_css_class (item.is_picked (f.key, "true") ? "suggested-action" : "flat");
            no.add_css_class (item.is_picked (f.key, "false") ? "suggested-action" : "flat");
            yes.clicked.connect (() => item.pick (f, "true"));
            no.clicked.connect (() => item.pick (f, "false"));
            yes_no.append (yes);
            yes_no.append (no);
            box.append (yes_no);
        }

        // свой вариант (custom) либо свободный ввод для строки/числа
        bool needs_entry = f.custom || f.options.is_empty;
        if (needs_entry) {
            var entry = new Gtk.Entry ();
            entry.text = item.get_custom (f.key);
            entry.has_frame = true;
            if (f.placeholder != "") {
                entry.placeholder_text = f.placeholder;
            } else if (f.custom || !f.options.is_empty) {
                entry.placeholder_text = f.field_type == "multiselect"
                                         ? _("свой вариант (Enter — добавить)")
                                         : _("свой вариант…");
            }
            if (f.field_type == "number" || f.field_type == "integer") {
                entry.set_input_purpose (Gtk.InputPurpose.DIGITS);
            }
            entry.changed.connect (() => {
                item.set_custom (f.key, entry.text);
                // строку не пересобираем (иначе теряется ввод) — только кнопку
                submit.sensitive = item.all_required_filled ();
            });
            if (f.field_type == "multiselect") {
                // Enter по полю — добавить свой вариант в список выбранных
                entry.activate.connect (() => {
                    var text = entry.text.strip ();
                    if (text != "") {
                        item.pick (f, text);
                        entry.set_text ("");
                        item.set_custom (f.key, "");
                        submit.sensitive = item.all_required_filled ();
                    }
                });
            }
            box.append (entry);
        }
        return box;
    }

    // -------------------------------------------------------------------
    // Автоскролл
    // -------------------------------------------------------------------

    private void scroll_to_bottom_if_near () {
        if (!follow_bottom) {
            return;
        }
        // прокрутка после завершения раскладки текущего цикла событий
        Idle.add (() => {
            var adj = scroller.vadjustment;
            if (adj.upper > adj.page_size) {
                adj.set_value (adj.upper - adj.page_size);
            }
            return Source.REMOVE;
        });
    }

    // Принудительный показ конца истории: при смене сессии (history_replaced)
    // и при начальной сборке вьюхи (открытие проекта). Раскладка асинхронная:
    // сразу после построения adjustment ещё нулевой, поэтому короткие повторы
    // каждые 120мс, пока page_size не станет реальным (или пока пользователь
    // не уйдёт от низа / не истечёт разумный запас попыток)
    private void force_bottom () {
        force_bottom_pending = true;
        follow_bottom = true;
        force_tries = 0;
        GLib.Timeout.add (120, () => {
            if (!force_bottom_pending) {
                return Source.REMOVE;
            }
            force_tries++;
            var adj = scroller.vadjustment;
            if (adj.page_size > 0) {
                if (adj.upper > adj.page_size) {
                    adj.set_value (adj.upper - adj.page_size);
                }
                force_bottom_pending = false;
                return Source.REMOVE;
            }
            if (force_tries >= 40) {
                force_bottom_pending = false;
                return Source.REMOVE;
            }
            return Source.CONTINUE;
        });
    }
}
