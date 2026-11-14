using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows.Forms;

namespace FatePosTool;

/// <summary>Search-and-pick dialog over xi.item constant names.</summary>
public sealed class ItemPickerForm : Form
{
    private readonly List<string> _allNames;
    private readonly TextBox _searchBox = new() { Dock = DockStyle.Top };
    private readonly ListBox _list = new() { Dock = DockStyle.Fill };

    public string? SelectedName { get; private set; }

    public ItemPickerForm(IEnumerable<string> names)
    {
        _allNames = names.ToList();

        Text = "Pick an item";
        Width = 380;
        Height = 460;
        StartPosition = FormStartPosition.CenterParent;
        MinimizeBox = false;
        MaximizeBox = false;

        var okButton = new Button { Text = "OK", DialogResult = DialogResult.OK, Dock = DockStyle.Right, Width = 80 };
        var cancelButton = new Button { Text = "Cancel", DialogResult = DialogResult.Cancel, Dock = DockStyle.Right, Width = 80 };
        var buttonPanel = new Panel { Dock = DockStyle.Bottom, Height = 36 };
        buttonPanel.Controls.Add(okButton);
        buttonPanel.Controls.Add(cancelButton);

        Controls.Add(_list);
        Controls.Add(_searchBox);
        Controls.Add(buttonPanel);

        _list.Items.AddRange(_allNames.Cast<object>().ToArray());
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

        AcceptButton = null;
        CancelButton = cancelButton;

        Load += (_, _) => _searchBox.Focus();
    }

    private void Filter()
    {
        string term = _searchBox.Text.Trim();
        var matches = string.IsNullOrEmpty(term)
            ? _allNames
            : _allNames.Where(n => n.Contains(term, StringComparison.OrdinalIgnoreCase)).ToList();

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
        if (_list.SelectedItem is string s)
        {
            SelectedName = s;
            DialogResult = DialogResult.OK;
            Close();
        }
    }
}
