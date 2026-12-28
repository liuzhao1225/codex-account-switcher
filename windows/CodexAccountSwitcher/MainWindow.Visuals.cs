using System;
using System.Globalization;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Media;
using CodexAccountSwitcher.Core;
using Path = System.Windows.Shapes.Path;

namespace CodexAccountSwitcher;

internal static class ThemeExtensions
{
    // Use dynamic references for C# controls just like DynamicResource in App.xaml.
    internal static T Themed<T>(this T element, DependencyProperty property, string key) where T : FrameworkElement
    {
        element.SetResourceReference(property, key);
        return element;
    }
}

public sealed partial class MainWindow
{
    // Windows-only actions don't require changes to the shared host's wire format.
    private string Local(string zh, string en, string it)
    {
        var language = State.Settings.Language == "system"
            ? CultureInfo.CurrentUICulture.TwoLetterISOLanguageName : State.Settings.Language;
        return language switch { "simplifiedChinese" or "zh" => zh, "italian" or "it" => it, _ => en };
    }

    private static string Shape(string name) => name switch
    {
        "switch" => "M3,7 H20 M16,3 L20,7 16,11 M21,17 H4 M8,13 L4,17 8,21",
        "back" => "M20,12 H4 M11,5 L4,12 11,19",
        "add" => "M12,4 V20 M4,12 H20",
        "close" => "M5,5 L19,19 M19,5 L5,19",
        "edit" => "M4,15 L16.5,2.5 Q17.5,1.5 18.5,2.5 L21.5,5.5 Q22.5,6.5 21.5,7.5 L9,20 3,21 Z M14,5 L19,10 M14,21 H21",
        "trash" => "M3,6 H21 M9,6 V3 H15 V6 M5,6 L6,20 Q6,21 7,21 H17 Q18,21 18,20 L19,6 M10,10 V17 M14,10 V17",
        "check" => "M4,12 L9.5,17.5 20,6.5",
        "refresh" => "M21,9 A9,9 0 0 0 5,6 L3,9 M3,3 V9 H9 M3,15 A9,9 0 0 0 19,18 L21,15 M21,21 V15 H15",
        "users" => "M15,20 V18 A6,4.5 0 0 0 9,13.5 A6.5,4.5 0 0 0 2.5,18 V20 M13,7 A4,4 0 1 1 5,7 A4,4 0 1 1 13,7 M16,3.5 C20.5,4.5 20.5,10 16,11 M17,14 Q22,15 21.5,20",
        "settings" => "M10,2 L14,2 15,4.5 17,5.5 19.5,5 21.5,8.5 19.8,10.7 19.8,13.3 21.5,15.5 19.5,19 17,18.5 15,19.5 14,22 10,22 9,19.5 7,18.5 4.5,19 2.5,15.5 4.2,13.3 4.2,10.7 2.5,8.5 4.5,5 7,5.5 9,4.5 Z M15.5,12 A3.5,3.5 0 1 1 8.5,12 A3.5,3.5 0 1 1 15.5,12",
        "import" => "M12,3 V15 M7,10 L12,15 17,10 M3,15 V19 Q3,21 5,21 H19 Q21,21 21,19 V15",
        "folder" => "M2.5,6 Q2.5,4 5,4 H10 L13,7 H20 Q22,7 22,9 V18 Q22,20 20,20 H5 Q2.5,20 2.5,18 Z M3,10 H21",
        "spark" => "M13,2 L4,14 H11 L10,22 20,10 H13 Z",
        "controls" => "M3,7 H7 M12,7 H21 M3,17 H12 M17,17 H21 M12,7 A2.5,2.5 0 1 1 7,7 A2.5,2.5 0 1 1 12,7 M17,17 A2.5,2.5 0 1 1 12,17 A2.5,2.5 0 1 1 17,17",
        "warning" => "M10.5,4 Q12,1.5 13.5,4 L22,18 Q23,20.5 20,20.5 H4 Q1,20.5 2,18 Z M12,9 V13 M12,16.5 V16.7",
        "codex" => "M7,6 L2,12 7,18 M17,6 L22,12 17,18 M14,3 L10,21",
        "antigravity" => "M2,18 C7,17 7,5 12,5 C17,5 17,17 22,18 M7,19 Q12,15 17,19",
        _ => throw new ArgumentException(name)
    };

    private static Viewbox Symbol(string name, double size = 17, string? color = null)
    {
        var path = new Path {
            Data = Geometry.Parse(Shape(name)), StrokeThickness = name == "check" ? 2.6 : 1.85,
            StrokeStartLineCap = PenLineCap.Round, StrokeEndLineCap = PenLineCap.Round,
            StrokeLineJoin = PenLineJoin.Round, Width = 24, Height = 24,
        };
        if (color == "White") path.Stroke = Brushes.White;
        else if (color != null) path.SetResourceReference(Path.StrokeProperty, color);
        else path.SetBinding(Path.StrokeProperty, new System.Windows.Data.Binding("Foreground") {
            RelativeSource = new System.Windows.Data.RelativeSource(System.Windows.Data.RelativeSourceMode.FindAncestor, typeof(Button), 1)
        });
        return new Viewbox { Width = size, Height = size, Child = path, VerticalAlignment = VerticalAlignment.Center };
    }

    private static StackPanel Inline(params UIElement[] children)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
        foreach (var child in children) row.Children.Add(child);
        return row;
    }

    private Border Card(UIElement child, double padding = 16, bool active = false) => new Border {
        BorderThickness = new Thickness(1),
        CornerRadius = new CornerRadius(15),
        Padding = new Thickness(padding), Child = child
    }.Themed(Border.BackgroundProperty, "ListSurface")
     .Themed(Border.BorderBrushProperty, active ? "AccentLine" : "Line");

    private Button CommandButton(string label, Action action, string? icon = null, bool primary = false, bool danger = false)
    {
        var content = Inline();
        if (icon != null) content.Children.Add(Symbol(icon, label.Length > 0 ? 16 : 18));
        if (label.Length > 0) content.Children.Add(new TextBlock {
            Text = label, FontSize = 13, FontWeight = FontWeights.SemiBold,
            Margin = new Thickness(icon == null ? 0 : 7, 0, 0, 0), VerticalAlignment = VerticalAlignment.Center
        });
        var button = new Button { Style = (Style)FindResource("CommandButton"), Content = content, IsEnabled = !IsBusy };
        if (primary) {
            var fill = danger ? "SolidDanger" : "SolidAccent";
            button.SetResourceReference(Button.BackgroundProperty, fill);
            button.SetResourceReference(Button.BorderBrushProperty, fill);
            button.Foreground = Brushes.White;
        } else if (danger) button.SetResourceReference(Button.ForegroundProperty, "Danger");
        if (label.Length == 0) button.Padding = new Thickness(6);
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => action();
        return button;
    }

    private Button IconButton(string label, string icon, Action action, bool quiet = false)
    {
        var button = CommandButton("", action, icon, danger: icon == "trash");
        button.ToolTip = label;
        AutomationProperties.SetName(button, label);
        if (quiet) {
            button.MinWidth = button.MinHeight = 32;
            button.Background = button.BorderBrush = Brushes.Transparent;
        }
        return button;
    }

    private Border Avatar(AccountRow row, double size = 40)
    {
        var initials = Text(row.Initials, size * (row.Initials.Length > 1 ? .35 : .43), bold: true);
        initials.HorizontalAlignment = HorizontalAlignment.Center;
        initials.Foreground = Brushes.White;
        var hue = row.Profile.Id.ToByteArray()[0] % 5;
        var (start, end) = hue switch {
            0 => ("#128C81", "#25A590"), 1 => ("#B45429", "#EA8C58"),
            2 => ("#4259D5", "#8596FF"), 3 => ("#3468B8", "#38A6D1"),
            _ => ("#8650C3", "#B188ED")
        };
        return new Border {
            Width = size, Height = size, CornerRadius = new CornerRadius(size * .36), Child = initials,
            Background = new LinearGradientBrush((Color)ColorConverter.ConvertFromString(start),
                (Color)ColorConverter.ConvertFromString(end), 45)
        };
    }

    private Border Status(bool active)
    {
        var color = active ? "ActiveInk" : "Accent";
        var label = Text(active ? T("active") : Local("切换", "Switch", "Cambia"), 12, bold: true);
        label.SetResourceReference(TextBlock.ForegroundProperty, color);
        label.Margin = new Thickness(5, 0, 0, 0);
        return new Border {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(10, 5, 10, 5), VerticalAlignment = VerticalAlignment.Center,
            Child = Inline(Symbol(active ? "check" : "switch", 14, color), label)
        }.Themed(Border.BackgroundProperty, active ? "ActiveFill" : "Selected");
    }
}
