using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows.Forms;

namespace FatePosTool;

/// <summary>
/// Search-and-pick dialog over every zone's mob templates. Only lets you
/// accept an entry that's actually in the list - the point is a GM can't
/// fat-finger a templateName that doesn't exist anywhere.
/// </summary>
public sealed class MobTemplatePickerForm : Form
{
    private readonly List<MobTemplateEntry> _allEntries;
    private readonly TextBox _searchBox = new() { Dock = DockStyle.Top };
    private readonly ListBox _list = new() { Dock = DockStyle.Fill };

    public MobTemplateEntry? SelectedEntry { get; private set; }

    public MobTemplatePickerForm(IEnumerable<MobTemplateEntry> entries)
    {
        _allEntries = entries.ToList();

        Text = "Pick a mob template (any zone)";
        Width = 420;
        Height = 480;
        StartPosition = FormStartPosition.CenterParent;
        MinimizeBox = false;
        MaximizeBox = false;

        var hint = new Label
        {
            Text = "Search by name or zone (e.g. \"goblin\" or \"valkurm\"):",
            Dock = DockStyle.Top,
            AutoSize = false,
            Height = 20,
        };

        var okButton = new Button { Text = "OK", DialogResult = DialogResult.OK, Dock = DockStyle.Right, Width = 80 };
        var cancelButton = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Dock = DockStyle.Right, Width = 80 };
        var buttonPanel = new Panel { Dock = DockStyle.Bottom, Height = 36 };
        buttonPanel.Controls.Add(okButton);
        buttonPanel.Controls.Add(cancelButton);

        Controls.Add(_list);
        Controls.Add(_searchBox);
        Controls.Add(hint);
        Controls.Add(buttonPanel);

        _list.Items.AddRange(_allEntries.Cast<object>().ToArray());
        if (_list.Items.Count > 0)
        {
            _list.SelectedIndex = 0;
        }

        _searchBox.TextChanged += (_, _) => Filter();
        _searchBox.KeyDown += (_, e) =>
        {
            if (e.KeyCode == Keys.Down && _list.Items.Count > 0)
            {
                _list.Focus();
                _list.SelectedIndex = 0;
                e.Handled = true;
            }
            else if (e.KeyCode == Keys.Enter)
            {
                Accept();
                e.Handled = true;
            }
        };
        _list.DoubleClick += (_, _) => Accept();
        okButton.Click += (_, _) => Accept();

        AcceptButton = null; // Enter is handled manually so it filters/selects instead of instantly closing.
        CancelButton = cancelButton;

        Load += (_, _) => _searchBox.Focus();
    }

    private void Filter()
    {
        string term = _searchBox.Text.Trim();
        var matches = string.IsNullOrEmpty(term)
            ? _allEntries
            : _allEntries.Where(e =>
                e.TemplateName.Contains(term, StringComparison.OrdinalIgnoreCase) ||
                e.ZoneFolder.Contains(term, StringComparison.OrdinalIgnoreCase)).ToList();

        _list.BeginUpdate();
        _list.Items.Clear();
        _list.Items.AddRange(matches.Cast<object>().ToArray());
        if (_list.Items.Count > 0)
        {
            _list.SelectedIndex = 0;
        }
        _list.EndUpdate();
    }

    private void Accept()
    {
        if (_list.SelectedItem is MobTemplateEntry e)
        {
            SelectedEntry = e;
            DialogResult = DialogResult.OK;
            Close();
        }
    }
}
