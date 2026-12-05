/*
 * Виртуальный список айтемов чата на GtkListView (виртуализация из коробки).
 * Factory пересобирает содержимое айтема под его тип; стриминг текста
 * приходит из модели как items_changed по позиции одного айтема.
 * Наследоваться от Gtk.ScrolledWindow в GTK4 нельзя (структура непрозрачна),
 * поэтому скролл — композиция внутри Gtk.Box.
 */

public class Iide.OpenCodeChatView : Gtk.Box {
    private weak OpenCodeChatModel model;
    private Gtk.ScrolledWindow scroller;

    public OpenCodeChatView (OpenCodeChatModel model) {
        this.model = model;
        this.set_orientation (Gtk.Orientation.VERTICAL);
        this.set_spacing (0);

        this.scroller = new Gtk.ScrolledWindow ();
        this.scroller.hscrollbar_policy = Gtk.PolicyType.NEVER;
        this.scroller.vexpand = true;
        this.append (scroller);

        var selection = new Gtk.NoSelection (model.items);
        var factory = new Gtk.SignalListItemFactory ();
        factory.setup.connect ((o) => {
            var list_item = o as Gtk.ListItem;
            if (list_item != null) {
                list_item.set_child (new Gtk.Box (Gtk.Orientation.VERTICAL, 2));
            }
        });
        factory.bind.connect ((o) => {
            var list_item = o as Gtk.ListItem;
            if (list_item != null) {
                fill_item (list_item);
            }
        });

        var list = new Gtk.ListView (selection, factory);
        this.scroller.set_child (list);

        model.items.items_changed.connect ((position, removed, added) => {
            scroll_to_bottom_if_near ();
        });
    }

    // -------------------------------------------------------------------
    // Заполнение одного айтема
    // -------------------------------------------------------------------

    private void fill_item (Gtk.ListItem list_item) {
        var box = list_item.get_child () as Gtk.Box;
        if (box == null) {
            return;
        }
        // полностью пересобираем содержимое контейнера под текущий тип айтема
        var child = box.get_first_child ();
        while (child != null) {
            var next = child.get_next_sibling ();
            box.remove (child);
            child = next;
        }

        var it = list_item.get_item ();
        var user_item = it as ChatUserItem;
        var text_item = it as ChatTextItem;
        var tool_item = it as ChatToolItem;
        var status_item = it as ChatStatusItem;
        var usage_item = it as ChatUsageItem;
        var perm_item = it as ChatPermissionItem;

        if (user_item != null) {
            box.append (make_bubble (user_item.text, "chat-user-bubble", Gtk.Align.END));
        } else if (text_item != null) {
            if (text_item.is_reasoning) {
                box.append (make_bubble (text_item.text, "chat-reasoning-bubble", Gtk.Align.START));
            } else {
                box.append (make_bubble (text_item.text, "chat-assistant-bubble", Gtk.Align.START));
            }
        } else if (tool_item != null) {
            box.append (make_tool_row (tool_item));
        } else if (perm_item != null) {
            box.append (make_permission_row (perm_item));
        } else if (status_item != null) {
            var label = new Gtk.Label (status_item.label);
            label.add_css_class ("chat-meta");
            label.add_css_class ("dim-label");
            label.xalign = 0;
            box.append (label);
        } else if (usage_item != null) {
            var label = new Gtk.Label (usage_item.formatted ());
            label.add_css_class ("chat-meta");
            label.add_css_class ("dim-label");
            label.xalign = 0;
            box.append (label);
        }
    }

    private Gtk.Widget make_bubble (string text, string css_class, Gtk.Align align) {
        var label = new Gtk.Label (text);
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

        var expander = new Gtk.Expander ("⚙ " + title);
        if (item.state == "error") {
            expander.add_css_class ("chat-tool-error");
        }

        var details_text = "";
        if (item.input_text != "") {
            details_text += "INPUT:\n" + item.input_text + "\n\n";
        }
        details_text += item.details == "" ? "—" : item.details;

        var details_label = new Gtk.Label (details_text);
        details_label.wrap = true;
        details_label.wrap_mode = Pango.WrapMode.CHAR;
        details_label.xalign = 0;
        details_label.yalign = 0;
        details_label.selectable = true;
        details_label.add_css_class ("chat-tool-details");
        details_label.add_css_class ("monospace");
        details_label.add_css_class ("dim-label");

        var details_scroll = new Gtk.ScrolledWindow ();
        details_scroll.vexpand = false;
        details_scroll.min_content_height = 0;
        details_scroll.max_content_height = 180;
        details_scroll.set_child (details_label);
        expander.set_child (details_scroll);

        return expander;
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

    // -------------------------------------------------------------------
    // Автоскролл к низу, если пользователь и так внизу
    // -------------------------------------------------------------------

    private void scroll_to_bottom_if_near () {
        var adj = this.scroller.vadjustment;
        if (adj == null) {
            return;
        }
        var distance = adj.get_upper () - (adj.get_value () + adj.get_page_size ());
        if (distance < 96) {
            Idle.add (() => {
                var a = this.scroller.vadjustment;
                if (a != null) {
                    a.set_value (a.get_upper ());
                }
                return Source.REMOVE;
            });
        }
    }
}
