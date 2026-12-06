/* application.vala
 *
 * Copyright 2026 kai
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program.  If not, see <https://www.gnu.org/licenses/>.
 *
 * SPDX-License-Identifier: GPL-3.0-or-later
 */

[CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
extern void add_provider_to_display (Gdk.Display display, Gtk.StyleProvider provider, uint priority);

public class Iide.Application : Adw.Application {
    private Iide.SettingsService settings;
    private Iide.AppActionsManager action_manager;

    public signal void zoom_changed (int zoom_level);

    public Application () {
        Object (
                application_id: "org.github.kai66673.iide",
                // HANDLES_OPEN: аргументы-файлы (`iide file.c`) приходят в open(),
                // иначе Gio печатает GLib-GIO-CRITICAL "can not open files" и ничего не открывает
                flags: ApplicationFlags.HANDLES_OPEN,
                resource_base_path: "/org/github/kai66673/iide"
        );
    }

    construct {
        settings = Iide.SettingsService.get_instance ();
        action_manager = Iide.AppActionsManager.get_instance ();

        register_builtin_actions ();
    }

    private void register_builtin_actions () {
        action_manager.register_action (this, new SaveAllAction (this));
        action_manager.register_action (this, new OpenProjectAction (this));
        action_manager.register_action (this, new PreferencesAction (this));
        action_manager.register_action (this, new ToggleMinimapAction (this));
        action_manager.register_action (this, new FuzzyFinderAction (this));
        action_manager.register_action (this, new SearchSymbolAction (this));
        action_manager.register_action (this, new SearchInFilesAction (this));
        action_manager.register_action (this, new ZoomInAction ());
        action_manager.register_action (this, new ZoomOutAction ());
        action_manager.register_action (this, new ZoomResetAction ());
        action_manager.register_action (this, new ExpandSelectionAction ());
        action_manager.register_action (this, new ShrinkSelectionAction ());
        action_manager.register_action (this, new QuitAction ());
        action_manager.register_action (this, new NavigationBackAction (this));
        action_manager.register_action (this, new NavigationForwardAction (this));
        action_manager.register_action (this, new ShowLineNumbersAction (this));
        action_manager.register_action (this, new ShowDiagnosticsMarksAction (this));
        action_manager.register_action (this, new ShowFoldingAction (this));
        action_manager.register_action (this, new FormatAction ());
        action_manager.register_action (this, new ToggleBreakpointAction ());
        action_manager.register_action (this, new ToggleBookmarkAction ());
        action_manager.register_action (this, new GotoNextBookmarkAction ());
        action_manager.register_action (this, new GotoPrevBookmarkAction ());
        action_manager.register_action (this, new ShowFindBarAction ());
        action_manager.register_action (this, new LspCodeActionsAction ());
        action_manager.register_action (this, new RenameSymbolAction ());
        action_manager.register_action (this, new ToggleOverwriteAction ());
        action_manager.register_action (this, new ShowOpenCodePanelAction ());
        action_manager.register_action (this, new OpenCodeNewChatAction ());
        // M4.3: контекстные экшены «из редактора в чат» (пункты контекстного меню
        // редактора, см. extra_menu в SourceView)
        action_manager.register_action (this, new OpenCodeAskSelectionAction (
            Iide.OpenCodeAskKind.EXPLAIN));
        action_manager.register_action (this, new OpenCodeAskSelectionAction (
            Iide.OpenCodeAskKind.REFACTOR));
        action_manager.register_action (this, new OpenCodeFixDiagnosticsAction ());
        // Мёртвый SimpleAction toggle-overwrite отсюда удалён: его группа
        // (simple_action_group) никуда не вставлялась, а акселератор на Insert
        // на уровне приложения перехватывал бы клавишу в VTE/диалогах.
        // Нативный per-view Insert у GtkSource.View остаётся; переключатель —
        // кнопка в оконном статус-баре + этот экшен (попадёт в палитру команд).
    }

    public Iide.SettingsService get_settings () {
        return settings;
    }

    public void register_embedded_fonts () {
        // Путь к шрифту в GResource
        // string font_path = "/org/github/kai66673/iide/fonts/SymbolsNerdFontMono-Regular.ttf";
        // var bytes = resources_lookup_data (font_path, ResourceLookupFlags.NONE);

        // В GTK4 для кастомных шрифтов из памяти используется PangoCairo и FontConfig
        // На Linux/Arch самый простой способ - создать временный конфиг
        // или использовать Fontconfig напрямую.

        // Но есть способ проще для GTK4 через CSS (начиная с новых версий):
        string css = """
            @font-face {
                font-family: "Symbols Nerd Font";
                src: url("resource:///org/github/kai66673/iide/fonts/SymbolsNerdFont-Regular.ttf");
            }
        """;
        var provider = new Gtk.CssProvider ();
        provider.load_from_bytes (new GLib.Bytes (css.data));
        add_provider_to_display (
                                 Gdk.Display.get_default (),
                                 provider,
                                 Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );
    }

    public override void startup () {
        base.startup ();

        // Инициализация дисплея — в startup, а не в activate: при запуске с файлами
        // GApplication вызывает open() вместо activate(), и без этого окна были бы без стилей
        var icon_theme = Gtk.IconTheme.get_for_display (Gdk.Display.get_default ());
        icon_theme.add_resource_path ("/org/github/kai66673/iide/icons");

        var css_provider = new Gtk.CssProvider ();
        css_provider.load_from_resource ("/org/github/kai66673/iide/style.css");
        add_provider_to_display (
                                 Gdk.Display.get_default (),
                                 css_provider,
                                 Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );

        var css_symbol_provider = new Gtk.CssProvider ();
        css_symbol_provider.load_from_resource ("/org/github/kai66673/iide/symbols/symbols.css");
        add_provider_to_display (
                                 Gdk.Display.get_default (),
                                 css_symbol_provider,
                                 Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );

        register_embedded_fonts ();
    }

    public override void activate () {
        base.activate ();

        if (this.active_window != null) {
            this.active_window.present ();
            return;
        }

        create_window_for_saved_project ();
    }

    // CLI/DBus аргументы-файлы: открываем в активном окне или создаём окно
    public override void open (GLib.File[] files, string hint) {
        var dirs = new Gee.ArrayList<GLib.File> ();
        var docs = new Gee.ArrayList<GLib.File> ();
        foreach (var file in files) {
            if (file.query_file_type (FileQueryInfoFlags.NONE, null) == FileType.DIRECTORY) {
                dirs.add (file);
            } else {
                docs.add (file);
            }
        }

        var win = this.active_window as Iide.Window;
        if (win != null) {
            // Каталог аргументом — открыть как проект (как выбор в WelcomeDialog)
            if (!dirs.is_empty) {
                open_project_in_window (win, dirs.get (0));
            }
            win.present ();
            win.open_files (docs.to_array ());
            return;
        }

        if (!dirs.is_empty) {
            // Запоминаем проект до создания окна — конструктор Window сам загрузит его из настроек
            var dir = dirs.get (0);
            settings.current_project_path = dir.get_path ();
            settings.add_recent_project (dir.get_path ());
            if (dir.get_parent () != null) {
                settings.last_open_directory = dir.get_parent ().get_path ();
            }
            create_main_window (dir);
        } else if (settings.current_project_path != "") {
            create_window_for_saved_project ();
        } else {
            // Сохранённого проекта нет: окно с корнем в папке первого файла;
            // настройки не трогаем — проект не загружаем (полупустой state для v1 осознанный)
            create_main_window (docs.get (0).get_parent ());
        }

        var new_win = this.active_window as Iide.Window;
        if (new_win != null) {
            new_win.open_files (docs.to_array ());
        }
    }

    private void create_window_for_saved_project () {
        string project_path = settings.current_project_path;
        if (project_path == null || project_path == "") {
            show_welcome_dialog ();
        } else {
            var project_root = GLib.File.new_for_path (project_path);
            create_main_window (project_root);
        }
    }

    private void open_project_in_window (Iide.Window win, GLib.File project_root) {
        // open_project_folder сам обновляет current_project_path/recent/last_open_directory
        win.session.project_manager.open_project_folder.begin (project_root);
    }

    public void show_welcome_dialog () {
        var welcome = new Iide.WelcomeDialog (this);

        welcome.project_selected.connect ((project_root) => {
            var settings = Iide.SettingsService.get_instance ();
            settings.current_project_path = project_root.get_path ();
            settings.add_recent_project (project_root.get_path ());
            if (project_root.get_parent () != null) {
                settings.last_open_directory = project_root.get_parent ().get_path ();
            }
            var main_win = new Iide.Window (this, project_root);
            main_win.present ();
            welcome.destroy ();
        });

        welcome.present ();
    }

    private void create_main_window (GLib.File project_root) {
        var win = new Iide.Window (this, project_root);
        win.present ();
    }
}

private class Iide.SaveAllAction : Iide.AppAction {
    private weak Iide.Application app;

    public SaveAllAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "save"; } }
    public override string name { get { return _("Save All"); } }
    public override string? description { get { return _("Save all open documents"); } }
    public override string? icon_name { get { return "document-save-symbolic"; } }
    public override string? category { get { return "File"; } }
    public override string? default_shortcut { get { return "<primary>s"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        win?.save_modified ();
    }
}

private class Iide.OpenProjectAction : Iide.AppAction {
    private weak Iide.Application app;

    public OpenProjectAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "open-project"; } }
    public override string name { get { return _("Open Project"); } }
    public override string? description { get { return _("Open a project folder"); } }
    public override string? icon_name { get { return "folder-open-symbolic"; } }
    public override string? category { get { return "File"; } }
    public override string? default_shortcut { get { return "<primary>o"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var win = app?.active_window as Iide.Window;
        if (win != null) {
            win.open_project_dialog ();
        } else {
            app?.show_welcome_dialog ();
        }
    }
}

private class Iide.PreferencesAction : Iide.AppAction {
    private weak Iide.Application app;

    public PreferencesAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "preferences"; } }
    public override string name { get { return _("Preferences"); } }
    public override string? description { get { return _("Open preferences dialog"); } }
    public override string? icon_name { get { return "preferences-system-symbolic"; } }
    public override string? category { get { return "Application"; } }
    public override string? default_shortcut { get { return "<primary>comma"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var dialog = new Iide.PreferencesDialog ();
        dialog.set_transient_for (app ? .active_window);
        dialog.present ();
    }
}

private class Iide.ToggleMinimapAction : Iide.AppAction {
    private weak Iide.Application app;

    public ToggleMinimapAction (Iide.Application app) {
        this.app = app;
        this.state = Iide.SettingsService.get_instance ().show_minimap;
    }

    public override string id { get { return "show-minimap"; } }
    public override string name { get { return _("Toggle Minimap"); } }
    public override string? description { get { return _("Show or hide the minimap"); } }
    public override string? icon_name { get { return "view-fullscreen-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override bool is_toggle { get { return true; } }
    public override string? default_shortcut { get { return "<primary>m"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var settings = Iide.SettingsService.get_instance ();
        state = !state;
        settings.show_minimap = state;

        state_changed (state);
        // Внешние изменения (диалог настроек, dconf) подхватывает
        // AppActionsManager — слушателем GSettings, см. track_external_toggle_changes
    }
}

private class Iide.ZoomInAction : Iide.AppAction {
    private Iide.SettingsService settings;

    public override string id { get { return "zoom-in"; } }
    public override string name { get { return _("Zoom In"); } }
    public override string? description { get { return _("Increase editor font size"); } }
    public override string? icon_name { get { return "zoom-in-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>plus"; } }

    public override bool can_execute () {
        settings = Iide.SettingsService.get_instance ();
        return settings.editor_font_size < Iide.FontSizeHelper.MAX_ZOOM_LEVEL;
    }

    public override void execute () {
        settings = Iide.SettingsService.get_instance ();
        var app = GLib.Application.get_default () as Iide.Application;
        settings.editor_font_size++;
        app?.zoom_changed (settings.editor_font_size);
    }
}

private class Iide.ZoomOutAction : Iide.AppAction {
    private Iide.SettingsService settings;

    public override string id { get { return "zoom-out"; } }
    public override string name { get { return _("Zoom Out"); } }
    public override string? description { get { return _("Decrease editor font size"); } }
    public override string? icon_name { get { return "zoom-out-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>minus"; } }

    public override bool can_execute () {
        settings = Iide.SettingsService.get_instance ();
        return settings.editor_font_size > Iide.FontSizeHelper.MIN_ZOOM_LEVEL;
    }

    public override void execute () {
        settings = Iide.SettingsService.get_instance ();
        var app = GLib.Application.get_default () as Iide.Application;
        settings.editor_font_size--;
        app?.zoom_changed (settings.editor_font_size);
    }
}

private class Iide.ZoomResetAction : Iide.AppAction {
    private Iide.SettingsService settings;

    public override string id { get { return "zoom-reset"; } }
    public override string name { get { return _("Zoom Reset"); } }
    public override string? description { get { return _("Reset editor font size to default"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>0"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        settings = Iide.SettingsService.get_instance ();
        var app = GLib.Application.get_default () as Iide.Application;
        settings.editor_font_size = Iide.FontSizeHelper.DEFAULT_ZOOM_LEVEL;
        app?.zoom_changed (settings.editor_font_size);
    }
}

private class Iide.ExpandSelectionAction : Iide.AppAction {
    public override string id { get { return "expand-selection"; } }
    public override string name { get { return _("Expand Selection"); } }
    public override string? description { get { return _("Expand the current selection"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>w"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            win.get_active_source_view () ? .expand_selection ();
        }
    }
}

private class Iide.ShrinkSelectionAction : Iide.AppAction {
    public override string id { get { return "shrink-selection"; } }
    public override string name { get { return _("Shrink Selection"); } }
    public override string? description { get { return _("Shrink the current selection"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary><shift>w"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            win.get_active_source_view () ? .shrink_selection ();
        }
    }
}

private class Iide.QuitAction : Iide.AppAction {
    public override string id { get { return "quit"; } }
    public override string name { get { return _("Quit"); } }
    public override string? description { get { return _("Quit the application"); } }
    public override string? icon_name { get { return "application-exit-symbolic"; } }
    public override string? category { get { return "Application"; } }
    public override string? default_shortcut { get { return "<primary>q"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            win.close ();
        } else {
            app?.quit ();
        }
    }
}

private class Iide.FuzzyFinderAction : Iide.AppAction {
    private weak Iide.Application app;

    public FuzzyFinderAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "fuzzy-finder"; } }
    public override string name { get { return _("Quick Open"); } }
    public override string? description { get { return _("Open a file quickly by name"); } }
    public override string? icon_name { get { return "system-search-symbolic"; } }
    public override string? category { get { return "File"; } }
    public override string? default_shortcut { get { return "<primary>p"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var dialog = new Iide.SearchWindow (win.session, win.session.document_manager);
            dialog.set_active_page ("files");
            dialog.present ();
        }
    }
}

private class Iide.SearchSymbolAction : Iide.AppAction {
    private weak Iide.Application app;

    public SearchSymbolAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "search-symbol"; } }
    public override string name { get { return _("Search  Symbol"); } }
    public override string? description { get { return _("Search Symbol in Project"); } }
    public override string? icon_name { get { return "system-search-symbolic"; } }
    public override string? category { get { return "Edit"; } }
    public override string? default_shortcut { get { return "<primary>t"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var dialog = new Iide.SearchWindow (win.session, win.session.document_manager);
            dialog.set_active_page ("symbols");
            dialog.present ();
        }
    }
}

private class Iide.SearchInFilesAction : Iide.AppAction {
    private weak Iide.Application app;

    public SearchInFilesAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "search-in-files"; } }
    public override string name { get { return _("Search in Files"); } }
    public override string? description { get { return _("Search for text in all project files"); } }
    public override string? icon_name { get { return "edit-find-symbolic"; } }
    public override string? category { get { return "Edit"; } }
    public override string? default_shortcut { get { return "<primary><shift>f"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var dialog = new Iide.SearchWindow (win.session, win.session.document_manager);
            dialog.set_active_page ("text");
            dialog.present ();
        }
    }
}

private class Iide.NavigationBackAction : Iide.AppAction {
    private weak Iide.Application app;

    public NavigationBackAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "navigation-back"; } }
    public override string name { get { return _("Navigation Back"); } }
    public override string? description { get { return _("Navigation Back"); } }
    public override string? icon_name { get { return "go-previous-symbolic"; } }
    public override string? category { get { return "Application"; } }
    public override string? default_shortcut { get { return "<Alt>Left"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            win.session.navigation_history_service.navigate_back ();
        }
    }
}

private class Iide.NavigationForwardAction : Iide.AppAction {
    private weak Iide.Application app;

    public NavigationForwardAction (Iide.Application app) {
        this.app = app;
    }

    public override string id { get { return "navigation-forward"; } }
    public override string name { get { return _("Navigation Forward"); } }
    public override string? description { get { return _("Navigation Forward"); } }
    public override string? icon_name { get { return "go-next-symbolic"; } }
    public override string? category { get { return "Application"; } }
    public override string? default_shortcut { get { return "<Alt>Right"; } }

    public override bool can_execute () {
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            win.session.navigation_history_service.navigate_forward ();
        }
    }
}

private class Iide.ShowLineNumbersAction : Iide.AppAction {
    private weak Iide.Application app;

    public ShowLineNumbersAction (Iide.Application app) {
        this.app = app;
        this.state = Iide.SettingsService.get_instance ().show_line_numbers;
    }

    public override string id { get { return "show-line-numbers"; } }
    public override string name { get { return _("Show Line Numbers"); } }
    public override string? description { get { return _("Show or hide line numbers gutter"); } }
    public override string? icon_name { get { return "view-fullscreen-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override bool is_toggle { get { return true; } }
    public override string? default_shortcut { get { return "<primary><Alt>n"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var settings = Iide.SettingsService.get_instance ();
        state = !state;
        settings.show_line_numbers = state;

        state_changed (state);
        // Внешние изменения (диалог настроек, dconf) подхватывает
        // AppActionsManager — слушателем GSettings, см. track_external_toggle_changes
    }
}

private class Iide.ShowDiagnosticsMarksAction : Iide.AppAction {
    private weak Iide.Application app;

    public ShowDiagnosticsMarksAction (Iide.Application app) {
        this.app = app;
        this.state = Iide.SettingsService.get_instance ().show_diagnostics_marks;
    }

    public override string id { get { return "show-diagnostics-marks"; } }
    public override string name { get { return _("Show Diagnostics"); } }
    public override string? description { get { return _("Show or hide diagnostics marks gutter"); } }
    public override string? icon_name { get { return "view-fullscreen-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override bool is_toggle { get { return true; } }
    public override string? default_shortcut { get { return "<primary><Alt>m"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var settings = Iide.SettingsService.get_instance ();
        state = !state;
        settings.show_diagnostics_marks = state;

        state_changed (state);
        // Внешние изменения (диалог настроек, dconf) подхватывает
        // AppActionsManager — слушателем GSettings, см. track_external_toggle_changes
    }
}

private class Iide.ShowFoldingAction : Iide.AppAction {
    private weak Iide.Application app;

    public ShowFoldingAction (Iide.Application app) {
        this.app = app;
        this.state = Iide.SettingsService.get_instance ().show_folding_gutter;
    }

    public override string id { get { return "show-folding-gutter"; } }
    public override string name { get { return _("Show Folding Gutter"); } }
    public override string? description { get { return _("Show or hide folding gutter"); } }
    public override string? icon_name { get { return "view-fullscreen-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override bool is_toggle { get { return true; } }
    public override string? default_shortcut { get { return "<primary><Alt>f"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var settings = Iide.SettingsService.get_instance ();
        state = !state;
        settings.show_folding_gutter = state;

        state_changed (state);
        // Внешние изменения (диалог настроек, dconf) подхватывает
        // AppActionsManager — слушателем GSettings, см. track_external_toggle_changes
    }
}

private class Iide.FormatAction : Iide.AppAction {
    public override string id { get { return "format"; } }
    public override string name { get { return _("Format"); } }
    public override string? description { get { return _("Format entire current document"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary><shift>i"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var source_view = win.get_active_source_view ();
            if (source_view != null) {
                source_view.lsp_document_client.format_document_async.begin ();
            }
        }
    }
}

private class Iide.ToggleBreakpointAction : Iide.AppAction {
    public override string id { get { return "toggle-breakpoint"; } }
    public override string name { get { return _("Toggle Breakpoint"); } }
    public override string? description { get { return _("Toggle breakpoint at current line"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "F8"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var text_view = win.get_active_text_view ();
            if (text_view != null) {
                text_view.toggle_mark_on_current_line (win.session.breakpoint_service);
            }
        }
    }
}

private class Iide.ToggleBookmarkAction : Iide.AppAction {
    public override string id { get { return "toggle-bookmark"; } }
    public override string name { get { return _("Toggle Bookmark"); } }
    public override string? description { get { return _("Toggle bookmark at current line"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>F2"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var text_view = win.get_active_text_view ();
            if (text_view != null) {
                text_view.toggle_mark_on_current_line (win.session.bookmark_service);
            }
        }
    }
}

private class Iide.GotoNextBookmarkAction : Iide.AppAction {
    public override string id { get { return "next-bookmark"; } }
    public override string name { get { return _("Next Bookmark"); } }
    public override string? description { get { return _("Goto next bookmark"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "F2"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        BookmarksNavigator.get_instance ().goto_next_bookmark ();
    }
}

private class Iide.GotoPrevBookmarkAction : Iide.AppAction {
    public override string id { get { return "prev-bookmark"; } }
    public override string name { get { return _("Previous Bookmark"); } }
    public override string? description { get { return _("Goto previous bookmark"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<shift>F2"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        BookmarksNavigator.get_instance ().goto_prev_bookmark ();
    }
}

private class Iide.ShowFindBarAction : Iide.AppAction {
    public override string id { get { return "show-findbar"; } }
    public override string name { get { return _("Show Find Bar"); } }
    public override string? description { get { return _("Show find bar in active editor"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<primary>f"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var text_view = win.get_active_text_view ();
            if (text_view != null) {
                text_view.show_search_bar ();
            }
        }
    }
}

private class Iide.ToggleOverwriteAction : Iide.AppAction {
    public override string id { get { return "toggle-overwrite"; } }
    public override string name { get { return _("Toggle Insert/Overwrite"); } }
    public override string? description { get { return _("Toggle overwrite mode in the focused editor"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "Edit"; } }
    // Акселератора на Insert намеренно нет: на уровне приложения он перехватывал
    // бы клавишу в VTE/диалогах; нативный per-view Insert GtkSource.View работает.
    public override string? default_shortcut { get { return null; } }

    public override bool can_execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        return win != null && win.focused_editor != null;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        var view = win ? .focused_editor;
        if (view != null) {
            view.source_view.overwrite = !view.source_view.overwrite;
        }
    }
}

private class Iide.LspCodeActionsAction : Iide.AppAction {
    public override string id { get { return "code-actions"; } }
    public override string name { get { return _("Code Actions"); } }
    public override string? description { get { return _("Show code actions menu in current row of active editor"); } }
    public override string? icon_name { get { return "zoom-original-symbolic"; } }
    public override string? category { get { return "View"; } }
    public override string? default_shortcut { get { return "<Alt>Return"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var source_view = win.get_active_source_view ();
            if (source_view != null) {
                source_view.show_code_actions_menu ();
            }
        }
    }
}

private class Iide.RenameSymbolAction : Iide.AppAction {
    public override string id { get { return "rename-symbol"; } }
    public override string name { get { return _("Rename Symbol"); } }
    public override string? description { get { return _("Rename the symbol under the cursor via LSP"); } }
    public override string? icon_name { get { return "edit-rename-symbolic"; } }
    public override string? category { get { return "Edit"; } }
    public override string? default_shortcut { get { return "<shift>F6"; } }

    public override bool can_execute () {
        return true;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win != null) {
            var source_view = win.get_active_source_view ();
            if (source_view != null) {
                source_view.show_rename_dialog ();
            }
        }
    }
}

private class Iide.ShowOpenCodePanelAction : Iide.AppAction {
    public override string id { get { return "show-opencode-panel"; } }
    public override string name { get { return _("Show OpenCode Panel"); } }
    public override string? description { get { return _("Show the OpenCode AI chat panel"); } }
    public override string? icon_name { get { return "chat-message-new-symbolic"; } }
    public override string? category { get { return "OpenCode"; } }
    // Без горячей клавиши по умолчанию — назначается на странице Shortcuts
    public override string? default_shortcut { get { return null; } }

    public override bool can_execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        win?.reveal_opencode_panel ();
    }
}

private class Iide.OpenCodeNewChatAction : Iide.AppAction {
    public override string id { get { return "opencode-new-chat"; } }
    public override string name { get { return _("OpenCode: New Chat"); } }
    public override string? description { get { return _("Start a new OpenCode conversation"); } }
    public override string? icon_name { get { return "document-new-symbolic"; } }
    public override string? category { get { return "OpenCode"; } }
    public override string? default_shortcut { get { return null; } }

    public override bool can_execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        return app ? .active_window is Iide.Window;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win == null) {
            return;
        }
        win.session.opencode_service.new_conversation ();
        win.reveal_opencode_panel ();
    }
}

// --- M4.3: контекстные экшены редактор → OpenCode ---------------------------
// Общие вспомогательные расчёты для трёх экшенов ниже: границы фрагмента и
// диагностики файла. Строки отдаём 1-базовыми и включительными — контракт
// PromptInput.FileAttachment (file:///…?start=N&end=M) проверен на сервере
// 2.4.5: start=10&end=12 вернул ровно sed -n '10,12p'
private class Iide.OpenCodeAskHelper {
    // диапазон строки под курсором, когда выделения нет
    public static int cursor_line (Iide.SourceView view) {
        unowned Gtk.TextBuffer buffer = view.get_buffer ();
        Gtk.TextIter iter;
        buffer.get_iter_at_mark (out iter, buffer.get_insert ());
        return iter.get_line () + 1;
    }

    // границы выделения в строках (1-базовые, включительно). GtkTextView
    // нормализует границы, но end может указывать на начало следующей строки
    // (выделение до конца строки) — тогда её не включаем
    public static bool selection_range (Iide.SourceView view,
                                        out int start_line, out int end_line) {
        start_line = 0;
        end_line = 0;
        unowned Gtk.TextBuffer buffer = view.get_buffer ();
        Gtk.TextIter start, end;
        if (!buffer.get_selection_bounds (out start, out end)) {
            return false;
        }
        start_line = start.get_line () + 1;
        end_line = end.get_line () + 1;
        if (end_line > start_line && end.get_line_offset () == 0) {
            end_line--;
        }
        if (end_line < start_line) {
            end_line = start_line;
        }
        return true;
    }

    // диагностики файла по всем LSP-серверам (per-server ключ в DiagnosticsService)
    public static Gee.ArrayList<Iide.LspDiagnostic> diagnostics_for_uri (
            Iide.WindowSession session, string uri) {
        var found = new Gee.ArrayList<Iide.LspDiagnostic> ();
        if (session.diagnostics_service == null || uri == "") {
            return found;
        }
        foreach (var by_uri in session.diagnostics_service.get_server_map ().values) {
            var list = by_uri.get (uri);
            if (list != null) {
                found.add_all (list);
            }
        }
        found.sort ((a, b) => {
            if (a.start_line != b.start_line) {
                return a.start_line - b.start_line;
            }
            return a.start_column - b.start_column;
        });
        return found;
    }

    private static string severity_name (int severity) {
        switch (severity) {
        case 1:
            return "ошибка";
        case 2:
            return "предупреждение";
        case 3:
            return "информация";
        default:
            return "подсказка";
        }
    }

    // текст списка диагностик для промпта; min/max — границы по строкам
    // (1-базовые, включительно), 0 если списков нет. Сообщения многострочные —
    // сворачиваем в одну строку, иначе список разъедетcя
    public static string format_diagnostics (Gee.ArrayList<Iide.LspDiagnostic> diags,
                                            out int min_line, out int max_line) {
        var sb = new StringBuilder ();
        min_line = 0;
        max_line = 0;
        int shown = 0;
        foreach (var d in diags) {
            if (shown >= 30) {
                sb.append_printf ("… и ещё %d\n", diags.size - shown);
                break;
            }
            sb.append_printf ("%s: %d:%d — %s\n", severity_name (d.severity),
                              d.start_line + 1, d.start_column + 1,
                              one_line (d.message));
            if (d.server_name != "") {
                sb.append_printf ("  [%s]\n", d.server_name);
            }
            int first = d.start_line + 1;
            int last = d.end_line + 1;
            if (min_line == 0 || first < min_line) {
                min_line = first;
            }
            if (last > max_line) {
                max_line = last;
            }
            shown++;
        }
        return sb.str;
    }

    private static string one_line (string text) {
        var parts = text.split ("\n");
        var flat = new StringBuilder ();
        foreach (var part in parts) {
            var trimmed = part.strip ();
            if (trimmed == "") {
                continue;
            }
            if (flat.len > 0) {
                flat.append (" | ");
            }
            flat.append (trimmed);
        }
        return flat.str;
    }
}

// «Объяснить выделение» / «Рефакторинг выделение»: промпт + file-вложение с
// диапазоном строк выделения (без выделения — строка под курсором)
private class Iide.OpenCodeAskSelectionAction : Iide.AppAction {
    // длиннее этого выделение не прикладываем во вложении — вместо этого в промпте
    // ссылка на файл и строки, а модель читает их сама
    private const int MAX_ATTACH_LINES = 600;

    private Iide.OpenCodeAskKind kind;

    public OpenCodeAskSelectionAction (Iide.OpenCodeAskKind kind) {
        this.kind = kind;
    }

    public override string id {
        get { return kind == Iide.OpenCodeAskKind.REFACTOR
                  ? "opencode-refactor-selection" : "opencode-explain-selection"; }
    }
    public override string name {
        get { return kind == Iide.OpenCodeAskKind.REFACTOR
                  ? _("Рефакторинг выделение") : _("Объяснить выделение"); }
    }
    public override string? description {
        get { return kind == Iide.OpenCodeAskKind.REFACTOR
                  ? _("Предложить рефакторинг выделенного фрагмента")
                  : _("Объяснить выделенный фрагмент кода"); }
    }
    public override string? icon_name {
        get { return kind == Iide.OpenCodeAskKind.REFACTOR
                  ? "edit-find-replace-symbolic" : "dialog-question-symbolic"; }
    }
    public override string? category { get { return "OpenCode"; } }
    // Горячих клавиш по умолчанию нет — по конвенции страницы Shortcuts, как у
    // show-opencode-panel
    public override string? default_shortcut { get { return null; } }

    public override bool can_execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        return win ? .get_active_source_view () != null;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win == null) {
            return;
        }
        var view = win.get_active_source_view ();
        if (view == null) {
            win.session.logger_service.warning ("OPENCODE",
                "Контекстный экшен: нет активного редактора");
            return;
        }
        if (!view.uri.has_prefix ("file://")) {
            win.session.logger_service.warning ("OPENCODE",
                "Контекстный экшен: редактор не файл: " + view.uri);
            return;
        }
        int start_line;
        int end_line;
        bool selected = Iide.OpenCodeAskHelper.selection_range (view,
                                                                out start_line, out end_line);
        if (!selected) {
            start_line = Iide.OpenCodeAskHelper.cursor_line (view);
            end_line = start_line;
        }
        win.session.logger_service.info ("OPENCODE",
            "Контекстный экшен: %s, %s, строки %d-%d%s".printf (
                kind == Iide.OpenCodeAskKind.REFACTOR ? "refactor" : "explain",
                selected ? "выделение" : "строка под курсором",
                start_line, end_line,
                view.buffer.get_modified () ? ", буфер не сохранён" : ""));
        // сверх порога фрагмент не прикладываем: вложение — это дорогой контекст
        // (лимит вложения 20 МБ, а не лимит окна модели), при нужде модель сама
        // читает файл read-инструментом; в промпте остаётся прямая ссылка на строки
        bool attach = end_line - start_line + 1 <= MAX_ATTACH_LINES;
        if (!attach) {
            win.session.logger_service.info ("OPENCODE",
                "Контекстный экшен: выделение %d строк > %d — вложение не прикладываем"
                    .printf (end_line - start_line + 1, MAX_ATTACH_LINES));
        }
        win.session.opencode_service.ask_about_range (view.uri, start_line, end_line,
                                                      kind, "",
                                                      view.buffer.get_modified (), attach);
        win.reveal_opencode_panel ();
    }
}

// «Исправить диагностику»: список диагностик файла берём из DiagnosticsService
// (по всем LSP-серверам), прикладываем диапазон, накрывающий все диагностики
// (с запасом), а не всю файл — иначе контекст дорогой
private class Iide.OpenCodeFixDiagnosticsAction : Iide.AppAction {
    private const int PAD_LINES = 60;
    // шире этого диапазона не прикладываем: файл целиком дешевле в разборе,
    // чем огородный ханк, и модель всё равно его прочитает сама
    private const int MAX_SPAN = 400;
    // но и целиком прикладываем не любой: файл длиннее этого отправляем без
    // вложения, с прямой ссылкой на диагностики в промпте (модель читает сама)
    private const int MAX_WHOLE_FILE_LINES = 900;

    public override string id { get { return "opencode-fix-diagnostics"; } }
    public override string name { get { return _("Исправить диагностику"); } }
    public override string? description { get { return _("Исправить диагностики LSP в текущем файле"); } }
    public override string? icon_name { get { return "edit-undo-symbolic"; } }
    public override string? category { get { return "OpenCode"; } }
    public override string? default_shortcut { get { return null; } }

    public override bool can_execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        return win ? .get_active_source_view () != null;
    }

    public override void execute () {
        var app = GLib.Application.get_default () as Iide.Application;
        var win = app ? .active_window as Iide.Window;
        if (win == null) {
            return;
        }
        var view = win.get_active_source_view ();
        if (view == null || !view.uri.has_prefix ("file://")) {
            return;
        }
        var diags = Iide.OpenCodeAskHelper.diagnostics_for_uri (win.session, view.uri);
        win.session.logger_service.info ("OPENCODE",
            "Диагностики файла для запроса: %d (%s)".printf (diags.size, view.uri));
        if (diags.is_empty) {
            win.session.opencode_service.chat_model.add_note (
                _("🩹 Диагностик в этом файле нет — править нечего"));
            win.reveal_opencode_panel ();
            return;
        }
        int min_line;
        int max_line;
        string text = Iide.OpenCodeAskHelper.format_diagnostics (diags, out min_line, out max_line);
        unowned Gtk.TextBuffer buffer = view.get_buffer ();
        int last_line = buffer.get_line_count ();
        int start_line = int.max (1, min_line - PAD_LINES);
        int end_line = int.min (last_line, max_line + PAD_LINES);
        bool attach = true;
        if (end_line - start_line + 1 > MAX_SPAN) {
            start_line = 0;     // 0 — приложить файл целиком (без ?start=&end=)
            end_line = 0;
            attach = last_line <= MAX_WHOLE_FILE_LINES;
        }
        win.session.logger_service.info ("OPENCODE",
            "Диапазон вложения для диагностик: %s".printf (
                attach
                    ? (start_line > 0 ? "%d-%d".printf (start_line, end_line) : "весь файл")
                    : "без вложения (в файле %d строк)".printf (last_line)));
        win.session.opencode_service.chat_model.add_note (
            _("🩹 Диагностик в файле: %d").printf (diags.size));
        win.session.opencode_service.ask_about_range (view.uri, start_line, end_line,
                                                      Iide.OpenCodeAskKind.FIX_DIAGNOSTICS,
                                                      text, view.buffer.get_modified (),
                                                      attach);
        win.reveal_opencode_panel ();
    }
}
