using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using CodexAccountSwitcher.Core;

namespace CodexAccountSwitcher;

public sealed partial class MainWindow : Window
{
    private const string AccountDragFormat = "CodexAccountSwitcher.AccountID";
    private readonly IAccountClient client;
    private readonly NativeSettings native;
    private readonly UpdateRestartHooks restartHooks;
    private readonly string dataPath;
    private readonly string updatesRoot;
    private readonly bool launchedInBackground;
    private readonly Func<DateTimeOffset> clock;
    private readonly DispatcherTimer stalenessTimer;
    private readonly List<ComboBox> activeComboBoxes = [];
    private ScrollViewer? scrollViewer;
    private string page = "accounts";
    private AccountRow? target;
    private string? localError;
    private bool closingForExit;
    private bool isDragging;
    private bool pendingBackgroundRender;
    public bool IsBusy => client.State.IsMutating;
    public string CurrentPage => page;
    internal string DataPath => dataPath;
    private AccountSnapshot State => client.State;
    private string T(string key) => State.Text(key);

    public MainWindow(
        IAccountClient client,
        NativeSettings? native = null,
        UpdateRestartHooks? restartHooks = null,
        string? dataPath = null,
        string? updatesRoot = null,
        bool launchedInBackground = false,
        Func<DateTimeOffset>? clock = null)
    {
        this.client = client;
        this.native = native ?? new NativeSettings();
        this.restartHooks = restartHooks ?? new UpdateRestartHooks(() => false, () => { }, () => Task.CompletedTask);
        this.dataPath = !string.IsNullOrWhiteSpace(dataPath)
            ? dataPath
            : Environment.GetEnvironmentVariable("CODEX_SWITCHER_DATA_HOME")
                ?? System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Codex Account Switcher");
        this.updatesRoot = updatesRoot ?? System.IO.Path.Combine(this.dataPath, "updates");
        this.launchedInBackground = launchedInBackground;
        this.clock = clock ?? (() => DateTimeOffset.UtcNow);
        stalenessTimer = new DispatcherTimer { Interval = TimeSpan.FromMinutes(1) };
        stalenessTimer.Tick += (_, _) => RefreshIfVisible();
        Icon = System.Windows.Media.Imaging.BitmapFrame.Create(App.IconUri);
        Title = "Codex Account Switcher";
        Width = Math.Min(572, SystemParameters.WorkArea.Width - 24);
        MaxHeight = SystemParameters.WorkArea.Height - 24;
        SizeToContent = SizeToContent.Height;
        WindowStyle = WindowStyle.SingleBorderWindow;
        ResizeMode = ResizeMode.CanMinimize;
        FontFamily = new FontFamily("Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI");
        UseLayoutRounding = true;
        SetResourceReference(BackgroundProperty, "Surface");
        ShowInTaskbar = true;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        SizeChanged += (_, e) => {
            if (e.HeightChanged && IsVisible && WindowState == WindowState.Normal)
                Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(FitToWorkArea));
        };
        client.Changed += OnExternalChanged; this.native.Changed += OnExternalChanged;
        IsVisibleChanged += (_, _) => {
            if (IsVisible) {
                stalenessTimer.Start();
                if (pendingBackgroundRender) {
                    pendingBackgroundRender = false;
                    Render(preserveScroll: true);
                }
            } else {
                stalenessTimer.Stop();
            }
        };
        PreviewKeyDown += (_, e) => { if (e.Key == Key.Escape && !IsBusy && page != "accounts") { Back(); e.Handled = true; } };
        Closing += (_, e) => {
            if (closingForExit) return;
            e.Cancel = true;
            Hide();
        };
        Closed += (_, _) => { stalenessTimer.Stop(); client.Changed -= OnExternalChanged; this.native.Changed -= OnExternalChanged; };
        Render();
    }

    private void FitToWorkArea()
    {
        if (!IsVisible || WindowState != WindowState.Normal || double.IsNaN(Top)) return;
        var handle = new System.Windows.Interop.WindowInteropHelper(this).Handle;
        var area = System.Windows.Forms.Screen.FromHandle(handle).WorkingArea;
        var scale = VisualTreeHelper.GetDpi(this).DpiScaleY;
        MaxHeight = Math.Max(1, area.Height / scale - 24);
        var min = area.Top / scale + 12;
        var max = Math.Max(min, area.Bottom / scale - ActualHeight - 12);
        if (Top > max || Top < min) Top = Math.Clamp(Top, min, max);
    }

    internal void RefreshIfVisible() { if (IsVisible) OnExternalChanged(); }

    private void OnExternalChanged()
    {
        if (page == "note") return;
        if (!IsVisible || isDragging || activeComboBoxes.Any(box => box.IsDropDownOpen)) {
            pendingBackgroundRender = true;
            return;
        }
        pendingBackgroundRender = false;
        Render(preserveScroll: true);
    }

    public void CloseForExit() { closingForExit = true; Close(); }

    public void OpenWindow()
    {
        if (State.IsAddingAccount) Navigate("manage");
        Show();
        if (WindowState == WindowState.Minimized) WindowState = WindowState.Normal;
        Activate();
        RefreshUsage();
    }
    internal void RefreshUsage() => _ = Run("refresh");
    public void Navigate(string destination) { page = destination; target = null; localError = null; Render(preserveScroll: false); }
    private async Task Run(string command, Guid? id = null, bool? value = null, string? language = null,
        Guid? targetAccountID = null, string? provider = null)
    {
        try { await client.CommandAsync(command, id, value, language, targetAccountID, provider); }
        catch (Exception ex) { localError = ex.Message; Render(preserveScroll: true); }
    }
    private TextBlock Text(string text, double size = 13, bool muted = false, bool bold = false) => new TextBlock {
        Text = text, FontSize = size,
        FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
        VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis
    }.Themed(TextBlock.ForegroundProperty, muted ? "Muted" : "Ink");
    private Border Rule() => new Border { Height = 1 }.Themed(Border.BackgroundProperty, "Line");
    private Grid Pair(UIElement left, UIElement right)
    {
        var grid = new Grid(); grid.ColumnDefinitions.Add(new ColumnDefinition()); grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(right, 1); grid.Children.Add(left); grid.Children.Add(right); return grid;
    }

    private void Back() => Navigate(page is "remove" or "note" ? "manage" : "accounts");

    private Grid Header()
    {
        var commands = Inline();
        var title = page switch {
            "manage" => T("manage"), "settings" => T("settings"), "note" => T("edit_account_note"),
            "switch" => T("switch"), "remove" => T("remove"),
            _ => Local("账号概览", "Accounts", "Account")
        };
        var label = Text(title, 21, bold: true);
        label.ToolTip = title;
        label.Margin = new Thickness(12, 0, 0, 0);
        UIElement first;
        if (page == "accounts") {
            first = new Border {
                Width = 37, Height = 37, CornerRadius = new CornerRadius(11),
                Child = Symbol("switch", 24, "White")
            }.Themed(Border.BackgroundProperty, "SolidAccent");
            if (State.Accounts.Length > 0) {
                var refresh = IconButton(Local("刷新额度", "Refresh usage", "Aggiorna utilizzo"), "refresh", RefreshUsage);
                refresh.Margin = new Thickness(0, 0, 8, 0);
                commands.Children.Add(refresh);
            }
            var settings = IconButton(T("settings"), "settings", () => Navigate("settings"));
            var holder = new Grid();
            holder.Children.Add(settings);
            if (native.AvailableUpdate != null)
                holder.Children.Add(new System.Windows.Shapes.Ellipse {
                    Width = 9, Height = 9, StrokeThickness = 1,
                    HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Top,
                    IsHitTestVisible = false
                }.Themed(System.Windows.Shapes.Shape.FillProperty, "Bar")
                 .Themed(System.Windows.Shapes.Shape.StrokeProperty, "Surface"));
            commands.Children.Add(holder);
            if (State.Accounts.Length > 0) {
                var manage = CommandButton(T("manage"), () => Navigate("manage"), "users", primary: true);
                manage.Margin = new Thickness(10, 0, 0, 0);
                commands.Children.Add(manage);
            }
        } else {
            first = IconButton(T("back"), "back", Back);
            if (page == "manage") {
                var register = CommandButton(T("register_current_account"), () => _ = Run("register"), "import");
                register.IsEnabled &= !State.IsAddingAccount;
                commands.Children.Add(register);
            }
        }
        var heading = new DockPanel();
        heading.Children.Add(first);
        heading.Children.Add(label);
        var header = Pair(heading, commands);
        header.Margin = new Thickness(22, 20, 22, 18);
        return header;
    }

    private Border Notice(string text, Button? action = null)
    {
        var copy = Text(text, 12.5);
        copy.SetResourceReference(TextBlock.ForegroundProperty, "Warning");
        copy.TextWrapping = TextWrapping.Wrap;
        copy.LineHeight = 21;
        var content = new DockPanel();
        var icon = Symbol("warning", 17, "Warning");
        icon.Margin = new Thickness(0, 2, 9, 0);
        icon.VerticalAlignment = VerticalAlignment.Top;
        content.Children.Add(icon);
        if (action != null) {
            DockPanel.SetDock(action, Dock.Right);
            action.Margin = new Thickness(6, 0, 0, 0);
            content.Children.Add(action);
        }
        content.Children.Add(copy);
        return new Border { Padding = new Thickness(14, 11, 14, 11),
            CornerRadius = new CornerRadius(10), Child = content, Margin = new Thickness(0, 0, 0, 12) }
            .Themed(Border.BackgroundProperty, "WarningFill");
    }

    private void Render(bool preserveScroll = false)
    {
        pendingBackgroundRender = false;
        var previousOffset = preserveScroll ? scrollViewer?.VerticalOffset ?? 0 : 0;
        activeComboBoxes.Clear();
        var body = new StackPanel { Margin = new Thickness(22, 1, 22, 22) };
        if (State.Error != null || localError != null) {
            body.Children.Add(Notice(localError ?? State.Error!, IconButton(Local("关闭", "Dismiss", "Chiudi"), "close", () => {
                localError = null; _ = Run("dismissError"); Render(preserveScroll: true);
            }, quiet: true)));
        }
        if (page is "switch" or "remove") Confirmation(body);
        else if (page == "settings") Settings(body);
        else if (page == "note" && target is { } edited) EditNote(body, edited.Profile);
        else Accounts(body, page == "manage");
        var viewer = new ScrollViewer {
            Content = body, VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled
        };
        if (previousOffset > 0) viewer.Loaded += (_, _) => viewer.ScrollToVerticalOffset(previousOffset);
        scrollViewer = viewer;
        var root = new DockPanel().Themed(Panel.BackgroundProperty, "Surface");
        var header = Header();
        DockPanel.SetDock(header, Dock.Top);
        root.Children.Add(header);
        root.Children.Add(viewer);
        Content = root;
    }

    private Guid? DraggedAccount(IDataObject data, AccountRow targetRow)
    {
        if (IsBusy || State.IsAddingAccount || !data.GetDataPresent(AccountDragFormat, autoConvert: false)
            || !Guid.TryParse(data.GetData(AccountDragFormat, autoConvert: false) as string, out var sourceID))
            return null;
        if (sourceID == targetRow.Profile.Id) return null;
        var source = State.Accounts.FirstOrDefault(account => account.Profile.Id == sourceID);
        return source != null && source.Profile.IsAntigravity == targetRow.Profile.IsAntigravity
            ? sourceID : null;
    }

    private TextBlock BuildSubscriptionLine(AccountRow row)
    {
        var presentation = row.SubscriptionView ?? new SubscriptionPresentation("pending");
        var now = clock();
        var block = Text(presentation.FormatPrimary(now, T), 12, muted: true);
        if (presentation.NeedsUpdate(now)) block.SetResourceReference(TextBlock.ForegroundProperty, "Warning");
        block.ToolTip = presentation.FormatDetail(now, T, CultureInfo.CurrentCulture);
        return block;
    }

    private void Accounts(StackPanel body, bool manage)
    {
        if (!manage && State.Accounts.Length == 0) {
            EmptyAccounts(body);
            return;
        }

        if (manage) {
            var addingCodex = State.IsAddingAccount && !string.Equals(State.AddingProvider, "antigravity", StringComparison.OrdinalIgnoreCase);
            var addingAntigravity = State.IsAddingAccount && string.Equals(State.AddingProvider, "antigravity", StringComparison.OrdinalIgnoreCase);
            var actions = new StackPanel();
            AppendAddAccountButton(actions, provider: "codex", isPending: addingCodex, isDisabled: addingAntigravity);
            actions.Children.Add(Rule());
            Grid.SetIsSharedSizeScope(actions, true);
            AppendAddAccountButton(actions, provider: "antigravity", isPending: addingAntigravity, isDisabled: addingCodex);
            var panel = Card(actions, 0);
            panel.Padding = new Thickness(14, 2, 14, 2);
            body.Children.Add(panel);
        }

        void AppendGroup(string key, AccountRow[] rows, bool identityConfirmed)
        {
            if (rows.Length == 0) return;
            var provider = T(key);
            var group = Text(provider, 14, bold: true);
            group.Margin = new Thickness(7, 0, 8, 0);
            var count = Text(rows.Length.ToString(CultureInfo.CurrentCulture), 12, muted: true, bold: true);
            count.HorizontalAlignment = HorizontalAlignment.Center;
            var heading = Inline(Symbol(key == "provider_codex" ? "codex" : "antigravity", 17, "Muted"), group,
                new Border { CornerRadius = new CornerRadius(6), MinWidth = 23,
                    Padding = new Thickness(5, 1, 5, 1), Child = count }.Themed(Border.BackgroundProperty, "Track"));
            var caption = manage ? (rows.Length > 1 ? T("drag_to_reorder") : "") :
                Local("剩余额度", "Quota remaining", "Quota residua");
            var section = Pair(heading, Text(caption, 12, muted: true));
            section.Margin = new Thickness(2, body.Children.Count == 0 ? 0 : 17, 2, 0);
            body.Children.Add(section);
            if (!identityConfirmed) {
                var warning = Notice(Local($"无法确认当前 {provider} 账号",
                    $"Could not confirm the active {provider} account.",
                    $"Impossibile confermare l’account {provider} attivo."));
                warning.Margin = new Thickness(0, 9, 0, 0);
                warning.Padding = new Thickness(13, 7, 13, 7);
                body.Children.Add(warning);
            }
            foreach (var row in rows) AppendAccountRow(body, row, manage, manage && rows.Length > 1);
        }

        AppendGroup("provider_codex", State.Accounts.Where(r => !r.Profile.IsAntigravity).ToArray(),
            State.ActiveIdentityConfirmed);
        AppendGroup("provider_antigravity", State.Accounts.Where(r => r.Profile.IsAntigravity).ToArray(),
            State.AntigravityActiveIdentityConfirmed);
    }

    private void EmptyAccounts(StackPanel body)
    {
        var content = new StackPanel();
        content.Children.Add((UIElement)((DataTemplate)FindResource("WelcomeArt")).LoadContent());
        var heading = Text(T("no_accounts"), 19, bold: true);
        heading.HorizontalAlignment = HorizontalAlignment.Center;
        heading.Margin = new Thickness(0, 12, 0, 6);
        content.Children.Add(heading);
        var hint = Text(State.IsAddingAccount ? T("sign_in_pending_hint") :
            Local("保存当前登录，或通过浏览器添加其他账号。", "Save your current login or add an account in your browser.",
                "Salva l’accesso corrente o aggiungi un account nel browser."), 13, muted: true);
        hint.TextAlignment = TextAlignment.Center;
        hint.TextWrapping = TextWrapping.Wrap;
        hint.Margin = new Thickness(0, 0, 0, 21);
        content.Children.Add(hint);
        var manage = CommandButton(T("manage"), () => Navigate("manage"), "users", primary: true);
        manage.HorizontalAlignment = HorizontalAlignment.Center;
        content.Children.Add(manage);
        body.Children.Add(Card(content, 20));
    }

    private void AppendAddAccountButton(StackPanel actions, string provider, bool isPending, bool isDisabled)
    {
        var isAntigravity = string.Equals(provider, "antigravity", StringComparison.OrdinalIgnoreCase);
        var labelKey = (isAntigravity, isPending) switch
        {
            (false, false) => "add_account",
            (false, true) => "cancel_add_account",
            (true, false) => "add_antigravity_account",
            (true, true) => "cancel_add_antigravity_account",
        };
        var hintKey = isPending ? "sign_in_pending_hint" : (isAntigravity ? "antigravity_sign_in_hint" : "sign_in_hint");
        var button = CommandButton(T(labelKey), () => _ = Run(isPending ? "cancelAdd" : "add", provider: provider), isPending ? "close" : "add", primary: !isPending && !isAntigravity, danger: isPending);
        button.IsEnabled &= !isDisabled;
        button.MinWidth = 174;
        var hint = Text(T(hintKey), 12, muted: true);
        hint.ToolTip = hint.Text;
        hint.Margin = new Thickness(14, 0, 0, 0);
        hint.TextWrapping = TextWrapping.Wrap;
        var row = new Grid { Margin = new Thickness(0, 12, 0, 12) };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto, SharedSizeGroup = "ProviderAction" });
        row.ColumnDefinitions.Add(new ColumnDefinition());
        row.Children.Add(button); Grid.SetColumn(hint, 1); row.Children.Add(hint);
        actions.Children.Add(row);
    }

    private void AppendAccountRow(StackPanel list, AccountRow row, bool manage, bool canReorder)
    {
        var active = State.IsActive(row.Profile);
        var avatar = Avatar(row);
        var details = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        var title = row.DisplayTitle;
        var name = Text(title, 15, bold: true);
        name.ToolTip = title;
        details.Children.Add(name);
        if (row.Profile.LabeledEmail is { } email) {
            var address = Text(email, 12, muted: true);
            address.ToolTip = email;
            address.Margin = new Thickness(0, 2, 0, 0);
            details.Children.Add(address);
        }
        if (!manage && !row.Profile.IsAntigravity) {
            var subscription = BuildSubscriptionLine(row);
            var metadata = new WrapPanel { Margin = new Thickness(0, 2, 0, 0) };
            subscription.TextWrapping = TextWrapping.Wrap;
            metadata.Children.Add(subscription);
            if (row.Usage is { } usage) {
                var count = usage.ResetCreditsRemaining?.ToString(CultureInfo.CurrentCulture) ?? T("unknown");
                var resets = Text(T("reset_credits") + ": " + count, 12, muted: true);
                var divider = Text("·", 12, muted: true);
                divider.Margin = new Thickness(8, 0, 8, 0);
                metadata.Children.Add(Inline(divider, resets));
            }
            details.Children.Add(metadata);
        }
        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(52) });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        avatar.HorizontalAlignment = HorizontalAlignment.Left;
        grid.Children.Add(avatar);
        Grid.SetColumn(details, 1);
        grid.Children.Add(details);
        if (manage) {
            UIElement action = active ? Status(true) :
                IconButton(T("remove"), "trash", () => { target = row; page = "remove"; Render(); }, quiet: true);
            if (active) AutomationProperties.SetName(action, T("active"));
            var edit = IconButton(T("edit_account_note"), "edit", () => { target = row; page = "note"; Render(); }, quiet: true);
            edit.IsEnabled &= !State.IsAddingAccount;
            edit.Margin = new Thickness(0, 0, 6, 0);
            var rowActions = Inline(edit, action);
            Grid.SetColumn(rowActions, 2);
            grid.Children.Add(rowActions);
            var item = Card(grid, 13, active);
            item.Margin = new Thickness(0, 9, 0, 0);
            if (canReorder) {
                var handle = Text("⠿", 18, muted: true);
                handle.FontFamily = new FontFamily("Segoe UI Symbol");
                handle.Cursor = Cursors.SizeAll;
                handle.ToolTip = T("drag_to_reorder");
                AutomationProperties.SetName(handle, T("drag_to_reorder"));
                handle.MouseMove += (_, e) => {
                    if (!IsBusy && !State.IsAddingAccount && e.LeftButton == MouseButtonState.Pressed) {
                        isDragging = true;
                        try {
                            DragDrop.DoDragDrop(handle, new DataObject(AccountDragFormat, row.Profile.Id.ToString()), DragDropEffects.Move);
                        } finally {
                            isDragging = false;
                            if (pendingBackgroundRender) { pendingBackgroundRender = false; Render(preserveScroll: true); }
                        }
                    }
                };
                grid.ColumnDefinitions.Insert(0, new ColumnDefinition { Width = new GridLength(26) });
                Grid.SetColumn(avatar, 1);
                Grid.SetColumn(details, 2);
                Grid.SetColumn(rowActions, 3);
                grid.Children.Add(handle);
                item.AllowDrop = true;
                item.DragOver += (_, e) => {
                    e.Effects = DraggedAccount(e.Data, row) != null ? DragDropEffects.Move : DragDropEffects.None;
                    e.Handled = true;
                };
                item.Drop += (_, e) => {
                    e.Handled = true;
                    if (DraggedAccount(e.Data, row) is { } sourceID)
                        _ = Run("move", sourceID, targetAccountID: row.Profile.Id);
                };
            }
            list.Children.Add(item);
        } else {
            var status = Status(active);
            var stale = row.UsageStatus == "stale" && !string.IsNullOrEmpty(row.UsageError) ? row.UsageError : null;
            FrameworkElement end = stale != null ? Inline(StaleUsageWarning(stale), status) : status;
            Grid.SetColumn(end, 2);
            grid.Children.Add(end);
            var content = new Grid();
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.Children.Add(grid);
            var usagePanel = new StackPanel { Margin = new Thickness(0, 3, 0, 0) };
            Grid.SetRow(usagePanel, 1);
            content.Children.Add(usagePanel);
            AccountUsage(usagePanel, row);
            var button = new Button {
                Content = content, Style = (Style)FindResource("AccountRow"),
                IsEnabled = !IsBusy,
                Margin = new Thickness(0, 10, 0, 0), Cursor = active ? Cursors.Arrow : Cursors.Hand,
            };
            button.SetResourceReference(Button.BorderBrushProperty, active ? "AccentLine" : "Line");
            AutomationProperties.SetName(button, title);
            AutomationProperties.SetHelpText(button, active ? T("active") : T("switch"));
            button.Click += (_, _) => { if (!active) { target = row; page = "switch"; Render(); } };
            list.Children.Add(button);
        }
    }

    private void AccountUsage(StackPanel panel, AccountRow row)
    {
        if (row.Usage is not { } usage) {
            var label = row.WorkspaceReverted ? T("workspace_reselect") :
                row.UsageStatus == "idle" ? T("usage") + " —" : T("usage_unavailable");
            var missing = Text(label, 12, muted: true);
            missing.TextWrapping = TextWrapping.Wrap;
            missing.Margin = new Thickness(0, 8, 0, 0);
            if (row.WorkspaceReverted) missing.SetResourceReference(TextBlock.ForegroundProperty, "Warning");
            missing.ToolTip = row.UsageError;
            AutomationProperties.SetHelpText(missing, row.UsageError ?? "");
            panel.Children.Add(missing);
            return;
        }
        if (row.Profile.IsAntigravity) {
            AppendAntigravityUsage(panel, usage);
            return;
        }
        if (State.Settings.ShowsFiveHourUsage && usage.FiveHourRemainingPercent is { } five && usage.FiveHourResetsAt is { } time)
            panel.Children.Add(UsageLine(T("five_hour"), five, Reset(time, false)));
        panel.Children.Add(UsageLine(T("weekly"), usage.RemainingPercent, Reset(usage.ResetsAt)));
        if (usage.CodexCreditBalance is { } balance) {
            var credits = Text(T("codex_credits") + ": " + balance, 12, muted: true);
            credits.ToolTip = credits.Text;
            credits.Margin = new Thickness(0, 7, 0, 0);
            panel.Children.Add(credits);
        }
    }

    private void AppendAntigravityUsage(StackPanel details, Usage usage)
    {
        var primaryLabel = !string.IsNullOrEmpty(usage.PrimaryGroupName) ? usage.PrimaryGroupName! : "Gemini";
        if (State.Settings.ShowsFiveHourUsage) {
            if (usage.FiveHourRemainingPercent is { } five)
                details.Children.Add(UsageLine($"{primaryLabel} {T("five_hour")}", five, Reset(usage.FiveHourResetsAt, false)));
            details.Children.Add(UsageLine($"{primaryLabel} {T("weekly")}", usage.RemainingPercent, Reset(usage.ResetsAt)));
            if (usage.SecondaryGroups is { } groups) {
                foreach (var group in groups) {
                    if (group.FiveHourRemainingPercent is { } gFive)
                        details.Children.Add(UsageLine($"{group.Name} {T("five_hour")}", gFive, Reset(group.FiveHourResetsAt, false)));
                    details.Children.Add(UsageLine($"{group.Name} {T("weekly")}", group.RemainingPercent, Reset(group.ResetsAt)));
                }
            }
        } else {
            details.Children.Add(UsageLine(primaryLabel, usage.RemainingPercent, Reset(usage.ResetsAt)));
            foreach (var group in usage.SecondaryGroups ?? [])
                details.Children.Add(UsageLine(group.Name, group.RemainingPercent, Reset(group.ResetsAt)));
        }
    }

    private void EditNote(StackPanel body, Profile profile)
    {
        var form = new StackPanel();
        var address = Text(profile.Email ?? profile.DisplayName, 15, bold: true);
        address.ToolTip = address.Text;
        address.Margin = new Thickness(0, 0, 0, 16);
        form.Children.Add(address);
        var input = new TextBox { Text = profile.Note ?? "", Margin = new Thickness(0, 7, 0, 6), MinHeight = 38, VerticalContentAlignment = VerticalAlignment.Center };
        AutomationProperties.SetName(input, T("account_note"));
        form.Children.Add(Text(T("account_note")));
        form.Children.Add(input);
        form.Children.Add(Text(T("account_note_hint"), 12, muted: true));
        var error = Text("", 12);
        error.SetResourceReference(TextBlock.ForegroundProperty, "Danger");
        error.TextWrapping = TextWrapping.Wrap;
        form.Children.Add(error);
        var actions = new StackPanel {
            Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 8, 0, 0),
        };
        var cancel = CommandButton(T("cancel"), () => Navigate("manage"));
        var save = CommandButton(T("save_account_note"), () => _ = SaveNoteAsync(), "check", primary: true);
        save.IsDefault = true;
        save.Margin = new Thickness(8, 0, 0, 0);
        actions.Children.Add(cancel);
        actions.Children.Add(save);
        form.Children.Add(actions);
        body.Children.Add(Card(form, 20));
        input.Loaded += (_, _) => input.Focus();

        async Task SaveNoteAsync()
        {
            form.IsEnabled = false;
            try {
                await client.SetAccountNoteAsync(profile.Id, input.Text);
                Navigate("manage");
            } catch (Exception ex) {
                error.Text = ex.Message;
                form.IsEnabled = true;
            }
        }
    }

    private TextBlock StaleUsageWarning(string error)
    {
        var warning = new TextBlock
        {
            Text = "\uE7BA",
            FontFamily = new FontFamily("Segoe MDL2 Assets"),
            FontSize = 15,
            VerticalAlignment = VerticalAlignment.Center,
            Margin = new Thickness(0, 0, 10, 0),
            ToolTip = error,
        };
        warning.SetResourceReference(TextBlock.ForegroundProperty, "Warning");
        AutomationProperties.SetName(warning, error);
        return warning;
    }

    private string? Reset(DateTimeOffset? date, bool includeDate = true)
    {
        if (date is not { } value) return null;
        var format = includeDate ? Local("M月d日 HH:mm", "MMM d HH:mm", "d MMM HH:mm") : "HH:mm";
        var culture = CultureInfo.GetCultureInfo(Local("zh-CN", "en-US", "it-IT"));
        return T("resets") + " " + value.ToLocalTime().ToString(format, culture);
    }

    private Grid UsageLine(string title, int percent, string? reset)
    {
        var grid = new Grid { Margin = new Thickness(0, 9, 0, 0) };
        var groupLabel = title != T("weekly") && title != T("five_hour");
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(groupLabel ? (State.Settings.ShowsFiveHourUsage ? 104 : 66) : 50) });
        grid.ColumnDefinitions.Add(new ColumnDefinition());
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(54) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(145) });
        var label = Text(title, 12, muted: true, bold: true);
        label.ToolTip = title;
        grid.Children.Add(label);
        var track = new Grid { Height = 7, VerticalAlignment = VerticalAlignment.Center };
        track.Children.Add(new Border { CornerRadius = new CornerRadius(4) }.Themed(Border.BackgroundProperty, "Track"));
        var color = percent <= 10 ? "Danger" : percent <= 25 ? "Orange" : groupLabel ? "Teal" : "Bar";
        var fill = new Border { CornerRadius = new CornerRadius(4), HorizontalAlignment = HorizontalAlignment.Left }
            .Themed(Border.BackgroundProperty, color);
        track.SizeChanged += (_, _) => fill.Width = track.ActualWidth * Math.Clamp(percent, 0, 100) / 100.0;
        track.Children.Add(fill);
        AutomationProperties.SetName(track, title + " " + percent + T("left"));
        Grid.SetColumn(track, 1);
        grid.Children.Add(track);
        var remaining = Text(percent + "%", 14, bold: true);
        remaining.HorizontalAlignment = HorizontalAlignment.Center;
        remaining.ToolTip = percent + T("left");
        if (percent <= 25) remaining.SetResourceReference(TextBlock.ForegroundProperty, percent <= 10 ? "Danger" : "Warning");
        Grid.SetColumn(remaining, 2);
        grid.Children.Add(remaining);
        if (reset != null) {
            var time = Text(reset, 12, muted: true);
            time.HorizontalAlignment = HorizontalAlignment.Right;
            time.ToolTip = reset;
            Grid.SetColumn(time, 3);
            grid.Children.Add(time);
        }
        return grid;
    }
    private void Confirmation(StackPanel body)
    {
        if (target == null) return;
        var content = new StackPanel();
        var identity = new DockPanel { Margin = new Thickness(0, 0, 0, 18) };
        var avatar = Avatar(target, 44);
        avatar.Margin = new Thickness(0, 0, 14, 0);
        identity.Children.Add(avatar);
        var details = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var heading = Text(T(page + "_title").Replace("%@", target.Profile.ConfirmationTitle), 16, bold: true);
        heading.TextWrapping = TextWrapping.Wrap;
        details.Children.Add(heading);
        var address = Text(target.Profile.Email ?? target.DisplayTitle, 13, muted: true);
        address.ToolTip = address.Text;
        address.Margin = new Thickness(0, 3, 0, 0);
        details.Children.Add(address);
        identity.Children.Add(details);
        content.Children.Add(identity);
        var copy = page == "switch"
            ? T(target.Profile.IsAntigravity ? "switch_antigravity_body_windows" : "switch_body_windows")
            : T("remove_body_windows");
        content.Children.Add(Notice(copy));
        var buttons = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right,
            Margin = new Thickness(0, 6, 0, 0) };
        buttons.Children.Add(CommandButton(T("cancel"), Back));
        var command = page;
        var id = target.Profile.Id;
        var confirm = CommandButton(T(command), () => { Back(); _ = Run(command, id); },
            command == "remove" ? "trash" : "switch", primary: true, danger: command == "remove");
        confirm.Margin = new Thickness(8, 0, 0, 0);
        confirm.IsDefault = true;
        buttons.Children.Add(confirm);
        content.Children.Add(buttons);
        body.Children.Add(Card(content, 20));
    }

    private ComboBox TrackedComboBox(string[] items, int selectedIndex)
    {
        var box = new ComboBox { Width = 160, VerticalAlignment = VerticalAlignment.Center, ItemsSource = items, SelectedIndex = selectedIndex };
        box.DropDownClosed += (_, _) => {
            if (pendingBackgroundRender) { pendingBackgroundRender = false; Render(preserveScroll: true); }
        };
        activeComboBoxes.Add(box);
        return box;
    }
    private void Settings(StackPanel body)
    {
        StackPanel Section(string key, string icon) {
            var panel = new StackPanel();
            var title = Text(T(key), 15, bold: true);
            title.Margin = new Thickness(8, 0, 0, 0);
            var header = Inline(Symbol(icon, 18, "Accent"), title);
            header.Margin = new Thickness(0, 1, 0, 7);
            panel.Children.Add(header);
            var card = Card(panel);
            card.Padding = new Thickness(18, 15, 18, 12);
            card.Margin = new Thickness(0, body.Children.Count == 0 ? 0 : 12, 0, 0);
            body.Children.Add(card);
            return panel;
        }
        var settings = Section("settings_general", "controls");
        void Toggle(string title, bool current, Action<bool> action) {
            var toggle = new CheckBox { IsChecked = current, Content = title, Style = (Style)FindResource("PreferenceSwitch") };
            AutomationProperties.SetName(toggle, title); toggle.Click += (_, _) => { try { action(toggle.IsChecked == true); } catch (Exception ex) { localError = ex.Message; Render(preserveScroll: true); } };
            settings.Children.Add(toggle);
        }
        Toggle(T("launch_at_login"), native.LaunchAtLogin, value => native.LaunchAtLogin = value);
        Toggle(T("show_tray_percentage"), State.Settings.ShowsMenuBarPercentage, value => _ = Run("percentage", value: value));
        var usageWindows = new[] { "fiveHour", "weekly" };
        var usageWindow = TrackedComboBox(new[] { T("five_hour"), T("weekly") }, State.Settings.StatusBarUsageWindow == "fiveHour" ? 0 : 1);
        usageWindow.SelectionChanged += (_, _) => { if (usageWindow.SelectedIndex >= 0) _ = Run("statusBarUsageWindow", language: usageWindows[usageWindow.SelectedIndex]); };
        AutomationProperties.SetName(usageWindow, T("status_bar_usage_window"));
        var usageWindowRow = Pair(Text(T("status_bar_usage_window")), usageWindow);
        usageWindowRow.Height = 48; settings.Children.Add(usageWindowRow);
        Toggle(T("show_five_hour_usage"), State.Settings.ShowsFiveHourUsage, value => _ = Run("fiveHour", value: value));
        var usageWindowHint = Text(T("status_bar_usage_window_hint"), 12, muted: true);
        usageWindowHint.TextWrapping = TextWrapping.Wrap;
        usageWindowHint.Margin = new Thickness(0, 0, 0, 6);
        settings.Children.Add(usageWindowHint);
        var languages = new[] { "system", "english", "simplifiedChinese", "italian" };
        var language = TrackedComboBox(new[] { T("system_default"), T("english"), T("simplified_chinese"), T("italian") }, Array.IndexOf(languages, State.Settings.Language));
        language.SelectionChanged += (_, _) => { if (language.SelectedIndex >= 0) _ = Run("language", language: languages[language.SelectedIndex]); };
        AutomationProperties.SetName(language, T("language"));
        var languageRow = Pair(Text(T("language")), language); languageRow.Height = 48; settings.Children.Add(languageRow);
        settings = Section("settings_automation", "spark");
        Toggle(T("auto_reset"), State.Settings.AutoResetEnabled, value => _ = Run("autoReset", value: value));
        var experimentHint = Text(T("auto_reset_hint"), 12, muted: true); experimentHint.TextWrapping = TextWrapping.Wrap; settings.Children.Add(experimentHint);
        var log = CommandButton(T("open_reset_log"), () => {
            try {
                System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(dataPath) { UseShellExecute = true });
            } catch (Exception ex) { localError = ex.Message; Render(preserveScroll: true); }
        }, "folder");
        log.HorizontalAlignment = HorizontalAlignment.Left;
        log.Margin = new Thickness(0, 10, 0, 7);
        settings.Children.Add(log);
        var lowUsageItems = Enumerable.Range(0, 100).Select(percent => percent == 0 ? T("low_usage_off") : $"{percent}%").ToArray();
        var lowUsage = TrackedComboBox(lowUsageItems, State.Settings.LowUsageThreshold is int threshold and >= 1 and <= 99 ? threshold : 0);
        AutomationProperties.SetName(lowUsage, T("low_usage_reminder"));
        lowUsage.SelectionChanged += async (_, _) => {
            if (lowUsage.SelectedIndex < 0) return;
            try { await client.SetLowUsageThresholdAsync(lowUsage.SelectedIndex == 0 ? (int?)null : lowUsage.SelectedIndex); }
            catch (Exception ex) { localError = ex.Message; Render(preserveScroll: true); }
        };
        var reminderRow = Pair(Text(T("low_usage_reminder")), lowUsage);
        reminderRow.Height = 48;
        settings.Children.Add(reminderRow);
        settings = Section("settings_updates", "refresh");
        Toggle(T("automatically_check_updates"), native.AutomaticallyCheckUpdates, value => native.AutomaticallyCheckUpdates = value);
        string hintText;
        Button check;
        if (native.IsInstalling) {
            hintText = native.DownloadPercent is { } pct
                ? T("update_downloading").Replace("%@", pct.ToString(CultureInfo.InvariantCulture))
                : T("update_installing");
            check = CommandButton(T("cancel"), () => native.CancelUpdate());
            check.IsEnabled = native.CanCancelInstall;
        } else if (native.AvailableUpdate is { } available) {
            hintText = native.UpdateError != null
                ? T(native.UpdateError)
                : T("update_available").Replace("%@", available.Version.ToString(3));
            check = CommandButton(T("update_action"), async () => await native.InstallUpdateAsync(
                restartHooks,
                launchedInBackground,
                updatesRoot));
            check.IsEnabled = !IsBusy && !State.IsAddingAccount;
        } else {
            hintText = T(native.UpdateError ?? "update_check_hint");
            check = CommandButton(T("check_for_updates"), async () => await native.CheckUpdatesAsync());
            check.IsEnabled = !native.IsChecking && !IsBusy;
        }
        var hint = Text(hintText, 12, muted: true); hint.Margin = new Thickness(0, 0, 0, 12); hint.TextWrapping = TextWrapping.Wrap; settings.Children.Add(hint); settings.Children.Add(Rule());
        var version = Pair(Text(T("current_version").Replace("%@", native.Version), 12), check); version.Margin = new Thickness(0, 12, 0, 0); settings.Children.Add(version);
    }
}
