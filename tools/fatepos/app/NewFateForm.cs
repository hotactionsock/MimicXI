using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq;
using System.Windows.Forms;

namespace FatePosTool;

public sealed class NewFateForm : Form
{
    private readonly PosFeed? _feed;
    private readonly int _declaredZoneId;
    private readonly IReadOnlyCollection<string> _existingIds;
    private readonly IReadOnlyList<MobTemplateEntry> _mobTemplates;
    private readonly Label _mobTemplateNote = new() { AutoSize = true, ForeColor = Color.DimGray };

    public NewFateSpec? Result { get; private set; }

    // Basics
    private readonly TextBox _idBox = new() { Width = 160 };
    private readonly TextBox _nameBox = new() { Width = 220 };
    private readonly TextBox _levelBox = new() { Width = 50, Text = "10" };
    private readonly TextBox _durationBox = new() { Width = 60, Text = "600" };
    private readonly CheckBox _chainOnlyBox = new() { Text = "Chain-only (won't trigger on its own)", AutoSize = true };
    private readonly TextBox _chainOnWinBox = new() { Width = 160 };
    private readonly TextBox _progressValBox = new() { Width = 40, Text = "1" };
    private readonly TextBox _mapPosBox = new() { Width = 60 };
    private readonly CheckBox _isBossBox = new() { Text = "Boss FATE", AutoSize = true };
    private readonly ComboBox _bossStarsBox = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 60, Enabled = false };
    private readonly TextBox _minCooldownBox = new() { Width = 60, Text = "5400", Enabled = false };
    private readonly TextBox _bossWarn1Box = new() { Width = 400, Enabled = false };
    private readonly TextBox _bossWarn2Box = new() { Width = 400, Enabled = false };
    private readonly ComboBox _objTypeBox = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 90 };
    private readonly TextBox _objCountBox = new() { Width = 50, Text = "10" };

    // Position
    private readonly Label _areaLiveLabel = new() { AutoSize = true, Text = "Live: (none)" };
    private readonly TextBox _areaRadiusBox = new() { Width = 60, Text = "20" };
    private readonly Label _areaValueLabel = new() { AutoSize = true, Text = "not captured - will be a TODO placeholder" };
    private readonly Button _areaCaptureButton = new() { Text = "Capture area center", Width = 160 };
    private readonly Label _entryValueLabel = new() { AutoSize = true, Text = "not captured - will be a TODO placeholder" };
    private readonly Button _entryCaptureButton = new() { Text = "Capture entry pos", Width = 160 };
    private double _areaX, _areaY, _areaZ; private bool _areaCaptured;
    private double _entryX, _entryY, _entryZ; private int _entryRot; private bool _entryCaptured;

    // Mobs
    private readonly DataGridView _mobGrid = new() { Width = 900, Height = 220, AllowUserToAddRows = true, AllowUserToDeleteRows = true, RowHeadersVisible = false };

    // Rewards & loot
    private readonly TextBox _rVG = new() { Width = 70, Text = "1000" };
    private readonly TextBox _rVS = new() { Width = 70, Text = "500" };
    private readonly TextBox _rVB = new() { Width = 70, Text = "250" };
    private readonly TextBox _rFG = new() { Width = 70, Text = "250" };
    private readonly TextBox _rFS = new() { Width = 70, Text = "125" };
    private readonly TextBox _rFB = new() { Width = 70, Text = "60" };
    private readonly DataGridView _lootGrid = new() { Width = 900, Height = 220, AllowUserToAddRows = true, AllowUserToDeleteRows = true, RowHeadersVisible = false };
    private readonly IReadOnlyList<string> _items;

    // Order must match the LootBand enum declaration - index i here is (LootBand)i.
    private static readonly string[] LootBandLabels =
    {
        "Victory: Guaranteed", "Victory: Bronze", "Victory: Silver", "Victory: Gold",
        "Fail: Guaranteed", "Fail: Bronze", "Fail: Silver", "Fail: Gold",
    };

    public NewFateForm(PosFeed? feed, int declaredZoneId, IReadOnlyCollection<string> existingIds, IReadOnlyList<MobTemplateEntry> mobTemplates, IReadOnlyList<string> items)
    {
        _items = items;
        _feed = feed;
        _declaredZoneId = declaredZoneId;
        _existingIds = existingIds;
        _mobTemplates = mobTemplates;

        Text = "New FATE";
        Width = 970;
        Height = 640;
        StartPosition = FormStartPosition.CenterParent;
        MinimizeBox = false;
        MaximizeBox = false;

        var tabs = new TabControl { Dock = DockStyle.Top, Height = 500 };
        tabs.TabPages.Add(BuildBasicsTab());
        tabs.TabPages.Add(BuildPositionTab());
        tabs.TabPages.Add(BuildMobsTab());
        tabs.TabPages.Add(BuildRewardsTab());
        Controls.Add(tabs);

        var okButton = new Button { Text = "Create", Left = 780, Top = 520, Width = 80, DialogResult = DialogResult.None };
        var cancelButton = new Button { Text = "Cancel", Left = 870, Top = 520, Width = 80, DialogResult = DialogResult.Cancel };
        okButton.Click += (_, _) => TryAccept();
        Controls.Add(okButton);
        Controls.Add(cancelButton);
        CancelButton = cancelButton;

        if (_feed?.Latest != null)
        {
            UpdateLiveLabel();
        }
    }

    private TabPage BuildBasicsTab()
    {
        var page = new TabPage("Basics");
        int y = 16;

        void Row(string label, Control control, int width = 90)
        {
            page.Controls.Add(new Label { Text = label, AutoSize = true, Left = 12, Top = y + 4 });
            control.Left = width; control.Top = y;
            page.Controls.Add(control);
            y += 30;
        }

        Row("Id:", _idBox);
        Row("Name:", _nameBox);
        Row("Level:", _levelBox);
        Row("Duration (s):", _durationBox, 110);
        page.Controls.Add(_chainOnlyBox); _chainOnlyBox.Left = 12; _chainOnlyBox.Top = y; y += 26;
        Row("Chain on win -> id:", _chainOnWinBox, 140);
        Row("Progress value:", _progressValBox, 120);
        Row("Map grid (e.g. I-8):", _mapPosBox, 150);

        page.Controls.Add(_isBossBox); _isBossBox.Left = 12; _isBossBox.Top = y; y += 26;
        _bossStarsBox.Items.AddRange(new object[] { "1 *", "2 **", "3 ***" });
        _bossStarsBox.SelectedIndex = 0;
        Row("Boss stars:", _bossStarsBox, 130);
        Row("Min cooldown (s):", _minCooldownBox, 130);
        page.Controls.Add(new Label { Text = "Boss warning 1:", AutoSize = true, Left = 12, Top = y + 4 });
        _bossWarn1Box.Left = 130; _bossWarn1Box.Top = y; page.Controls.Add(_bossWarn1Box); y += 26;
        page.Controls.Add(new Label { Text = "Boss warning 2:", AutoSize = true, Left = 12, Top = y + 4 });
        _bossWarn2Box.Left = 130; _bossWarn2Box.Top = y; page.Controls.Add(_bossWarn2Box); y += 32;

        _objTypeBox.Items.AddRange(new object[] { "kill", "defend", "collect" });
        _objTypeBox.SelectedIndex = 0;
        Row("Objective type:", _objTypeBox, 120);
        Row("Objective count:", _objCountBox, 130);

        _isBossBox.CheckedChanged += (_, _) =>
        {
            _minCooldownBox.Enabled = _bossStarsBox.Enabled = _bossWarn1Box.Enabled = _bossWarn2Box.Enabled = _isBossBox.Checked;
        };

        var note = new Label
        {
            Text = "defend/collect need extra hand-authored data (defense posts / collection\npoints) this tool doesn't generate yet - the objective block will still be\nwritten correctly.",
            AutoSize = true, Left = 12, Top = y + 6, ForeColor = Color.DimGray,
        };
        page.Controls.Add(note);

        return page;
    }

    private TabPage BuildPositionTab()
    {
        var page = new TabPage("Position");

        page.Controls.Add(new Label { Text = "Area (aggro/spawn radius):", AutoSize = true, Left = 12, Top = 16, Font = new Font(Font, FontStyle.Bold) });
        page.Controls.Add(new Label { Text = "Radius:", AutoSize = true, Left = 12, Top = 48 });
        _areaRadiusBox.Left = 70; _areaRadiusBox.Top = 44;
        page.Controls.Add(_areaRadiusBox);
        _areaValueLabel.Left = 150; _areaValueLabel.Top = 48;
        page.Controls.Add(_areaValueLabel);
        _areaCaptureButton.Left = 12; _areaCaptureButton.Top = 76;
        _areaCaptureButton.Click += (_, _) => CaptureArea();
        page.Controls.Add(_areaCaptureButton);

        page.Controls.Add(new Label { Text = "Entry NPC / herald position:", AutoSize = true, Left = 12, Top = 130, Font = new Font(Font, FontStyle.Bold) });
        _entryValueLabel.Left = 12; _entryValueLabel.Top = 158;
        page.Controls.Add(_entryValueLabel);
        _entryCaptureButton.Left = 12; _entryCaptureButton.Top = 184;
        _entryCaptureButton.Click += (_, _) => CaptureEntry();
        page.Controls.Add(_entryCaptureButton);

        _areaLiveLabel.Left = 12; _areaLiveLabel.Top = 230;
        page.Controls.Add(_areaLiveLabel);

        var note = new Label
        {
            Text = "Leave either uncapped to write a \"TODO: !pos survey\" placeholder instead -\nyou can fill it in later from the main slot list, same as any other event.",
            AutoSize = true, Left = 12, Top = 260, ForeColor = Color.DimGray,
        };
        page.Controls.Add(note);

        if (_feed != null)
        {
            _feed.Updated += _ => BeginInvoke(UpdateLiveLabel);
        }

        return page;
    }

    private void UpdateLiveLabel()
    {
        var r = _feed?.Latest;
        _areaLiveLabel.Text = r == null
            ? "Live: (no reading yet)"
            : $"Live: X {r.X:0.000}  Y {r.Y:0.000}  Z {r.Z:0.000}  Rot {r.Rot}  Zone {r.Zone}" +
              (_declaredZoneId != 0 && r.Zone != _declaredZoneId ? $"  (WARNING: expected zone {_declaredZoneId})" : "");
    }

    private void CaptureArea()
    {
        var r = _feed?.Latest;
        if (r == null)
        {
            MessageBox.Show(this, "No live position yet. Stand in-game and type !pos.", "No reading");
            return;
        }
        _areaX = r.X; _areaY = r.Y; _areaZ = r.Z; _areaCaptured = true;
        _areaValueLabel.Text = $"{r.X:0.000}, {r.Y:0.000}, {r.Z:0.000} (captured)";
    }

    private void CaptureEntry()
    {
        var r = _feed?.Latest;
        if (r == null)
        {
            MessageBox.Show(this, "No live position yet. Stand in-game and type !pos.", "No reading");
            return;
        }
        _entryX = r.X; _entryY = r.Y; _entryZ = r.Z; _entryRot = r.Rot; _entryCaptured = true;
        _entryValueLabel.Text = $"{r.X:0.000}, {r.Y:0.000}, {r.Z:0.000}, rot {r.Rot} (captured)";
    }

    private TabPage BuildMobsTab()
    {
        var page = new TabPage("Mobs");

        _mobGrid.Left = 12; _mobGrid.Top = 40;

        // Pick is leftmost and first-focused so it isn't missed - it's the
        // only way to set templateName when a catalog is available.
        _mobGrid.Columns.Add(new DataGridViewButtonColumn
        {
            Name = "Pick",
            HeaderText = "",
            Text = "Pick...",
            UseColumnTextForButtonValue = true,
            Width = 70,
        });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn
        {
            Name = "TemplateName",
            HeaderText = "templateName (any zone's mobs.yaml)",
            Width = 220,
            ReadOnly = _mobTemplates.Count > 0,
        });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "TemplateZoneId", Visible = false });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "DisplayName", HeaderText = "Display name", Width = 180 });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "Count", HeaderText = "Count", Width = 60 });
        _mobGrid.Columns.Add(new DataGridViewCheckBoxColumn { Name = "IsBoss", HeaderText = "Boss", Width = 45 });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "HpMultiplier", HeaderText = "HP x", Width = 50 });
        _mobGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "Size", HeaderText = "Size", Width = 50 });
        _mobGrid.Columns.Add(new DataGridViewCheckBoxColumn { Name = "Navmesh", HeaderText = "Navmesh random", Width = 110 });
        page.Controls.Add(_mobGrid);

        int newRowIdx = _mobGrid.Rows.Add();
        _mobGrid.Rows[newRowIdx].Cells["Count"].Value = "1";
        _mobGrid.Rows[newRowIdx].Cells["HpMultiplier"].Value = "1";
        _mobGrid.Rows[newRowIdx].Cells["Navmesh"].Value = true;

        _mobGrid.CellClick += (_, e) =>
        {
            if (e.RowIndex < 0 || _mobGrid.Rows[e.RowIndex].IsNewRow || _mobGrid.Columns[e.ColumnIndex].Name != "Pick")
            {
                return;
            }

            if (_mobTemplates.Count == 0)
            {
                MessageBox.Show(this,
                    "No mob template catalog found (couldn't locate/parse data/zones/*/mobs.yaml under the repo). Type the template name manually - it won't be validated.",
                    "Template list unavailable");
                return;
            }

            using var picker = new MobTemplatePickerForm(_mobTemplates);
            if (picker.ShowDialog(this) != DialogResult.OK || picker.SelectedEntry == null)
            {
                return;
            }

            var entry = picker.SelectedEntry;
            var row = _mobGrid.Rows[e.RowIndex];
            row.Cells["TemplateName"].Value = entry.TemplateName;

            bool crossZone = entry.ZoneId != 0 && entry.ZoneId != _declaredZoneId;
            row.Cells["TemplateZoneId"].Value = crossZone ? entry.ZoneId.ToString() : "";
            row.Cells["TemplateName"].ToolTipText = crossZone
                ? $"Borrowed from {entry.ZoneFolder} (zone {entry.ZoneId}) - templateZoneId will be written."
                : "";

            var displayCell = row.Cells["DisplayName"];
            if (string.IsNullOrWhiteSpace(Convert.ToString(displayCell.Value)))
            {
                displayCell.Value = entry.TemplateName.Replace('_', ' ');
            }
        };

        var header = new Label
        {
            Text = _mobTemplates.Count > 0
                ? $"{_mobTemplates.Count} template(s) found across all zones - use \"Pick...\" to choose one; typing directly is disabled so a mob group can't reference a template that doesn't exist. Picking one from a different zone writes templateZoneId automatically."
                : "Couldn't find/parse data/zones/*/mobs.yaml under the repo - templateName is free-typed and unvalidated. Set the fate_zones folder path so it points inside the repo (data/zones/ three levels up) to enable the picker.",
            AutoSize = true, MaximumSize = new Size(880, 0), Left = 12, Top = 12, ForeColor = Color.DimGray,
        };
        page.Controls.Add(header);

        var note = new Label
        {
            Text = "\"Navmesh random\" checked = spawnPoints is left empty and the engine\n" +
                   "picks a new valid point on the zone's navmesh every time this group\n" +
                   "spawns (zero survey work). Unchecked = writes N \"TODO: !pos survey\"\n" +
                   "placeholders you fill in (or batch-randomize once) from the main window.",
            AutoSize = true, Left = 12, Top = 268, ForeColor = Color.DimGray,
        };
        page.Controls.Add(note);

        return page;
    }

    private TabPage BuildRewardsTab()
    {
        var page = new TabPage("Rewards && Loot");

        page.Controls.Add(new Label { Text = "EXP rewards:", AutoSize = true, Left = 12, Top = 16, Font = new Font(Font, FontStyle.Bold) });
        page.Controls.Add(new Label { Text = "Gold", AutoSize = true, Left = 140, Top = 40 });
        page.Controls.Add(new Label { Text = "Silver", AutoSize = true, Left = 220, Top = 40 });
        page.Controls.Add(new Label { Text = "Bronze", AutoSize = true, Left = 300, Top = 40 });

        page.Controls.Add(new Label { Text = "Victory:", AutoSize = true, Left = 12, Top = 66 });
        _rVG.Left = 140; _rVG.Top = 62; page.Controls.Add(_rVG);
        _rVS.Left = 220; _rVS.Top = 62; page.Controls.Add(_rVS);
        _rVB.Left = 300; _rVB.Top = 62; page.Controls.Add(_rVB);

        page.Controls.Add(new Label { Text = "Fail:", AutoSize = true, Left = 12, Top = 96 });
        _rFG.Left = 140; _rFG.Top = 92; page.Controls.Add(_rFG);
        _rFS.Left = 220; _rFS.Top = 92; page.Controls.Add(_rFS);
        _rFB.Left = 300; _rFB.Top = 92; page.Controls.Add(_rFB);

        int y = 140;
        page.Controls.Add(new Label { Text = "Loot:", AutoSize = true, Left = 12, Top = y, Font = new Font(Font, FontStyle.Bold) });
        y += 24;

        var lootHeader = new Label
        {
            Text = _items.Count > 0
                ? $"{_items.Count} item(s) available - use \"Pick...\" to choose one; typing directly is disabled. \"Tier\" sets the drop weight using this codebase's documented convention (weights out of 1000); it's ignored for the Guaranteed band, which always drops."
                : "Couldn't find/parse scripts/enum/item.lua under the repo - item is free-typed and unvalidated.",
            AutoSize = true, MaximumSize = new Size(880, 0), Left = 12, Top = y, ForeColor = Color.DimGray,
        };
        page.Controls.Add(lootHeader);
        y += 32;

        _lootGrid.Left = 12; _lootGrid.Top = y;
        _lootGrid.Columns.Add(new DataGridViewButtonColumn { Name = "Pick", HeaderText = "", Text = "Pick...", UseColumnTextForButtonValue = true, Width = 70 });
        var bandColumn = new DataGridViewComboBoxColumn { Name = "Band", HeaderText = "Band", Width = 130, FlatStyle = FlatStyle.Flat };
        bandColumn.Items.AddRange(LootBandLabels);
        _lootGrid.Columns.Add(bandColumn);
        _lootGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "Item", HeaderText = "Item", Width = 260, ReadOnly = true });
        var tierColumn = new DataGridViewComboBoxColumn { Name = "Tier", HeaderText = "Tier (weight)", Width = 160, FlatStyle = FlatStyle.Flat };
        // Plain strings, not LootTier objects: DataGridViewComboBoxCell is
        // notoriously unreliable with custom-object Items (selections can
        // silently fail to commit and the cell reverts to its old display) -
        // strings are the well-trodden path. The weight is looked back up by
        // label in BuildLootRows().
        tierColumn.Items.AddRange(LootTier.All.Select(t => t.Label).ToArray());
        _lootGrid.Columns.Add(tierColumn);
        page.Controls.Add(_lootGrid);

        // DataGridViewComboBoxCell throws "value is not valid" for any row
        // whose combo cells haven't been explicitly seeded (its default is an
        // empty string, which matches nothing in either combo's Items) - this
        // hits every row the grid's own "click here to add a row" feature
        // creates, not just the first one. DefaultValuesNeeded seeds each new
        // row the instant it's created, before the grid ever tries to paint
        // or validate it. DataError is kept as a safety net on top.
        _lootGrid.DefaultValuesNeeded += (_, e) =>
        {
            e.Row.Cells["Band"].Value = LootBandLabels[1];
            e.Row.Cells["Tier"].Value = LootTier.All[0].Label;
        };
        _lootGrid.DataError += (_, e) => { e.ThrowException = false; };

        // ComboBox cells otherwise only fire CellValueChanged after the cell
        // loses focus - commit immediately so the Tier column's read-only
        // state updates the instant Band changes, not after clicking away.
        _lootGrid.CurrentCellDirtyStateChanged += (_, _) =>
        {
            if (_lootGrid.IsCurrentCellDirty)
            {
                _lootGrid.CommitEdit(DataGridViewDataErrorContexts.Commit);
            }
        };

        _lootGrid.CellClick += (_, e) =>
        {
            if (e.RowIndex < 0 || _lootGrid.Rows[e.RowIndex].IsNewRow || _lootGrid.Columns[e.ColumnIndex].Name != "Pick")
            {
                return;
            }

            if (_items.Count == 0)
            {
                MessageBox.Show(this, "No item catalog found (couldn't locate/parse scripts/enum/item.lua). Loot can't be added without it.", "Item list unavailable");
                return;
            }

            using var picker = new ItemPickerForm(_items);
            if (picker.ShowDialog(this) != DialogResult.OK || picker.SelectedName == null)
            {
                return;
            }

            _lootGrid.Rows[e.RowIndex].Cells["Item"].Value = picker.SelectedName;
        };

        _lootGrid.CellValueChanged += (_, e) =>
        {
            if (e.RowIndex < 0 || _lootGrid.Columns[e.ColumnIndex].Name != "Band")
            {
                return;
            }
            var row = _lootGrid.Rows[e.RowIndex];
            bool isGuaranteed = (Convert.ToString(row.Cells["Band"].Value) ?? "").EndsWith("Guaranteed", StringComparison.Ordinal);
            row.Cells["Tier"].ReadOnly = isGuaranteed;
            if (isGuaranteed)
            {
                row.Cells["Tier"].Value = null;
            }
            else if (row.Cells["Tier"].Value == null)
            {
                row.Cells["Tier"].Value = LootTier.All[0].Label;
            }
        };

        return page;
    }

    private List<LootRowSpec> BuildLootRows()
    {
        var rows = new List<LootRowSpec>();
        foreach (DataGridViewRow row in _lootGrid.Rows)
        {
            if (row.IsNewRow)
            {
                continue;
            }

            string item = Convert.ToString(row.Cells["Item"].Value)?.Trim() ?? "";
            if (string.IsNullOrWhiteSpace(item))
            {
                continue;
            }

            int bandIndex = Array.IndexOf(LootBandLabels, Convert.ToString(row.Cells["Band"].Value));
            if (bandIndex < 0)
            {
                continue;
            }

            var band = (LootBand)bandIndex;
            string tierLabel = Convert.ToString(row.Cells["Tier"].Value) ?? "";
            bool isGuaranteedBand = band is LootBand.VictoryGuaranteed or LootBand.FailGuaranteed;
            int weight = isGuaranteedBand
                ? 0
                : LootTier.All.FirstOrDefault(t => t.Label == tierLabel)?.Weight ?? LootTier.All[0].Weight;

            rows.Add(new LootRowSpec { Band = band, ItemName = item, Weight = weight });
        }

        return rows;
    }

    private static bool TryInt(string s, out int value) => int.TryParse(s, NumberStyles.Integer, CultureInfo.InvariantCulture, out value);
    private static bool TryDouble(string s, out double value) => double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out value);

    private void TryAccept()
    {
        string id = _idBox.Text.Trim();
        string name = _nameBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(id) || string.IsNullOrWhiteSpace(name))
        {
            MessageBox.Show(this, "Id and Name are required.", "Missing fields");
            return;
        }
        if (_existingIds.Contains(id))
        {
            MessageBox.Show(this, $"An event with id \"{id}\" already exists in this file.", "Duplicate id");
            return;
        }
        if (!TryInt(_levelBox.Text, out int level) || !TryInt(_durationBox.Text, out int duration) ||
            !TryInt(_progressValBox.Text, out int progressVal) || !TryInt(_objCountBox.Text, out int objCount) ||
            !TryDouble(_areaRadiusBox.Text, out double radius))
        {
            MessageBox.Show(this, "Level, duration, progress value, objective count and radius must be numbers.", "Invalid input");
            return;
        }

        var groups = new List<NewMobGroupSpec>();
        foreach (DataGridViewRow row in _mobGrid.Rows)
        {
            if (row.IsNewRow)
            {
                continue;
            }

            string template = Convert.ToString(row.Cells["TemplateName"].Value)?.Trim() ?? "";
            if (string.IsNullOrWhiteSpace(template))
            {
                continue;
            }

            if (!TryInt(Convert.ToString(row.Cells["Count"].Value) ?? "1", out int count) || count < 1)
            {
                count = 1;
            }
            TryDouble(Convert.ToString(row.Cells["HpMultiplier"].Value) ?? "1", out double hpMult);
            TryDouble(Convert.ToString(row.Cells["Size"].Value) ?? "0", out double size);
            int? templateZoneId = TryInt(Convert.ToString(row.Cells["TemplateZoneId"].Value) ?? "", out int tzid) ? tzid : null;

            groups.Add(new NewMobGroupSpec
            {
                TemplateName = template,
                TemplateZoneId = templateZoneId,
                DisplayName = Convert.ToString(row.Cells["DisplayName"].Value)?.Trim() is { Length: > 0 } dn ? dn : template,
                Count = count,
                IsBoss = row.Cells["IsBoss"].Value is true,
                HpMultiplier = hpMult <= 0 ? 1 : hpMult,
                Size = size,
                UseNavmeshRandom = row.Cells["Navmesh"].Value is true,
            });
        }

        if (groups.Count == 0)
        {
            MessageBox.Show(this, "Add at least one mob group with a template name.", "No mobs");
            return;
        }

        Result = new NewFateSpec
        {
            Id = id,
            Name = name,
            Level = level,
            Duration = duration,
            ChainOnly = _chainOnlyBox.Checked,
            ChainOnWin = _chainOnWinBox.Text.Trim(),
            ProgressVal = progressVal,
            MapPos = _mapPosBox.Text.Trim(),
            IsBoss = _isBossBox.Checked,
            BossStars = _bossStarsBox.SelectedIndex + 1,
            MinCooldown = TryInt(_minCooldownBox.Text, out int mc) ? mc : 5400,
            BossWarning1 = _bossWarn1Box.Text.Trim(),
            BossWarning2 = _bossWarn2Box.Text.Trim(),
            ObjectiveType = (string)_objTypeBox.SelectedItem!,
            ObjectiveCount = objCount,
            AreaCaptured = _areaCaptured,
            AreaX = _areaX, AreaY = _areaY, AreaZ = _areaZ, AreaRadius = radius,
            EntryCaptured = _entryCaptured,
            EntryX = _entryX, EntryY = _entryY, EntryZ = _entryZ, EntryRot = _entryRot,
            MobGroups = groups,
            RewardVictoryGold = TryInt(_rVG.Text, out int rvg) ? rvg : 0,
            RewardVictorySilver = TryInt(_rVS.Text, out int rvs) ? rvs : 0,
            RewardVictoryBronze = TryInt(_rVB.Text, out int rvb) ? rvb : 0,
            RewardFailGold = TryInt(_rFG.Text, out int rfg) ? rfg : 0,
            RewardFailSilver = TryInt(_rFS.Text, out int rfs) ? rfs : 0,
            RewardFailBronze = TryInt(_rFB.Text, out int rfb) ? rfb : 0,
            LootRows = BuildLootRows(),
        };

        DialogResult = DialogResult.OK;
        Close();
    }
}
