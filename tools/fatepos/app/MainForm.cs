using System;
using System.Collections.Generic;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Windows.Forms;

namespace FatePosTool;

public sealed class MainForm : Form
{
    private readonly AppSettings _settings;
    private PosFeed? _feed;
    private BatchFeed? _batchFeed;
    private List<MobTemplateEntry>? _mobTemplateCache;
    private string? _mobTemplateCacheRoot;
    private List<string>? _itemCache;
    private string? _itemCacheRoot;

    private readonly TextBox _liveFilePathBox = new() { Width = 420 };
    private readonly TextBox _zonesPathBox = new() { Width = 420 };
    private readonly Label _liveReadoutLabel = new() { AutoSize = true, Font = new Font(FontFamily.GenericMonospace, 10) };
    private readonly Label _zoneWarningLabel = new() { AutoSize = true, ForeColor = Color.DarkRed };

    private readonly ComboBox _zoneFileCombo = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 300 };
    private readonly ListBox _fateList = new() { Width = 250, Height = 380 };
    private readonly ListView _slotList = new() { View = View.Details, FullRowSelect = true, MultiSelect = false, Width = 460, Height = 200 };
    private readonly Label _progressLabel = new() { AutoSize = true };

    private readonly GroupBox _fateSettingsBox = new() { Text = "FATE settings" };
    private readonly TextBox _metaIdBox = new() { Width = 160 };
    private readonly TextBox _metaNameBox = new() { Width = 220 };
    private readonly TextBox _metaLevelBox = new() { Width = 45 };
    private readonly TextBox _metaDurationBox = new() { Width = 55 };
    private readonly TextBox _metaProgressBox = new() { Width = 35 };
    private readonly ComboBox _metaObjTypeBox = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 85 };
    private readonly TextBox _metaObjCountBox = new() { Width = 45 };
    private readonly Label _metaBossStarsLabel = new() { Text = "Boss stars", AutoSize = true, Visible = false };
    private readonly ComboBox _metaBossStarsBox = new() { DropDownStyle = ComboBoxStyle.DropDownList, Width = 60, Visible = false };
    private readonly Label _metaBossWarn1Label = new() { Text = "Boss warning 1:", AutoSize = true, Visible = false };
    private readonly TextBox _metaBossWarn1Box = new() { Width = 415, Height = 36, Multiline = true, WordWrap = true, Visible = false };
    private readonly Label _metaBossWarn2Label = new() { Text = "Boss warning 2:", AutoSize = true, Visible = false };
    private readonly TextBox _metaBossWarn2Box = new() { Width = 415, Height = 36, Multiline = true, WordWrap = true, Visible = false };
    private readonly TextBox _metaRVG = new() { Width = 55 };
    private readonly TextBox _metaRVS = new() { Width = 55 };
    private readonly TextBox _metaRVB = new() { Width = 55 };
    private readonly TextBox _metaRFG = new() { Width = 55 };
    private readonly TextBox _metaRFS = new() { Width = 55 };
    private readonly TextBox _metaRFB = new() { Width = 55 };
    private readonly Label _metaContextLabel = new() { AutoSize = true, ForeColor = Color.DimGray };
    private readonly Button _metaSaveButton = new() { Text = "Save id/name/level/rewards/mobs/loot", Width = 240 };

    private readonly DataGridView _mobsGrid = new() { Width = 415, Height = 155, AllowUserToAddRows = false, AllowUserToDeleteRows = false, RowHeadersVisible = false };
    private readonly DataGridView _lootGrid = new() { Width = 415, Height = 170, AllowUserToAddRows = true, AllowUserToDeleteRows = true, RowHeadersVisible = false };
    private static readonly string[] LootBandLabels =
    {
        "Victory: Guaranteed", "Victory: Bronze", "Victory: Silver", "Victory: Gold",
        "Fail: Guaranteed", "Fail: Bronze", "Fail: Silver", "Fail: Gold",
    };

    private readonly GroupBox _editorBox = new() { Text = "Selected slot" };
    private readonly TextBox _xBox = new() { Width = 90 };
    private readonly TextBox _yBox = new() { Width = 90 };
    private readonly TextBox _zBox = new() { Width = 90 };
    private readonly TextBox _rotBox = new() { Width = 60 };
    private readonly Label _rotLabel = new() { Text = "Rot", AutoSize = true };
    private readonly Label _radiusLabel = new() { Text = "Radius", AutoSize = true, Visible = false };
    private readonly TextBox _radiusBox = new() { Width = 60, Visible = false };
    private readonly TextBox _mapPosBox = new() { Width = 90 };
    private readonly Button _captureButton = new() { Text = "Capture live pos", Width = 140 };
    private readonly Button _saveButton = new() { Text = "Save this position", Width = 140 };

    private readonly GroupBox _randomBox = new() { Text = "Randomize spawn points (navmesh)" };
    private readonly TextBox _randCenterX = new() { Width = 70 };
    private readonly TextBox _randCenterY = new() { Width = 70 };
    private readonly TextBox _randCenterZ = new() { Width = 70 };
    private readonly TextBox _randRadius = new() { Width = 60 };
    private readonly TextBox _randCount = new() { Width = 40 };
    private readonly Label _randGroupLabel = new() { AutoSize = true };
    private readonly TextBox _randCommandBox = new() { Width = 290, ReadOnly = true };
    private readonly Button _randCopyButton = new() { Text = "Copy command", Width = 140 };
    private readonly Button _randRollButton = new() { Text = "Randomize this spawn", Width = 150 };
    private readonly Random _rng = new();
    private readonly Label _randBatchStatusLabel = new() { AutoSize = true, ForeColor = Color.DimGray };
    private readonly Button _randApplyButton = new() { Text = "Apply batch to group", Width = 190 };

    private readonly ListBox _log = new() { Width = 1060, Height = 110, Font = new Font(FontFamily.GenericMonospace, 8.5f) };

    private FateZoneFile? _currentFile;

    public MainForm()
    {
        Text = "FatePos - MimicXI FATE survey tool";
        Width = 1100;
        Height = 990;

        // CenterScreen picks whatever monitor Windows currently considers
        // active, which on a multi-monitor setup can be a secondary display -
        // pin explicitly to the primary monitor's working area instead, and
        // clamp the size down if that monitor is smaller than our default.
        var workingArea = Screen.PrimaryScreen?.WorkingArea ?? new Rectangle(0, 0, 1280, 900);
        Width = Math.Min(Width, workingArea.Width);
        Height = Math.Min(Height, workingArea.Height);
        StartPosition = FormStartPosition.Manual;
        Location = new Point(
            workingArea.Left + (workingArea.Width - Width) / 2,
            workingArea.Top + (workingArea.Height - Height) / 2);

        _settings = AppSettings.Load();
        _liveFilePathBox.Text = _settings.LiveFilePath;
        _zonesPathBox.Text = _settings.FateZonesPath;

        BuildLayout();
        WireEvents();

        // Deferred to Load (fires once the window handle exists): PosFeed/BatchFeed
        // poll on a background timer and call BeginInvoke as soon as they see an
        // existing live.json, which can happen within the first 300ms tick. Before
        // the handle exists, BeginInvoke has nothing to marshal onto and blocks
        // forever - starting the constructor with a live.json already on disk
        // (e.g. from an active Ashita session) hangs the app with no window and
        // no exception.
        Load += (_, _) =>
        {
            if (!string.IsNullOrWhiteSpace(_settings.LiveFilePath))
            {
                StartFeed(_settings.LiveFilePath);
            }
            if (!string.IsNullOrWhiteSpace(_settings.FateZonesPath) && Directory.Exists(_settings.FateZonesPath))
            {
                PopulateZoneFiles();
            }
        };
    }

    private void BuildLayout()
    {
        int y = 12;

        var liveFileLabel = new Label { Text = "Ashita live.json path:", AutoSize = true, Left = 12, Top = y + 4 };
        _liveFilePathBox.Left = 170; _liveFilePathBox.Top = y;
        var browseLive = new Button { Text = "Browse...", Left = 600, Top = y - 1, Width = 90 };
        browseLive.Click += (_, _) => BrowseLiveFile();
        Controls.AddRange(new Control[] { liveFileLabel, _liveFilePathBox, browseLive });
        y += 34;

        var zonesLabel = new Label { Text = "fate_zones folder:", AutoSize = true, Left = 12, Top = y + 4 };
        _zonesPathBox.Left = 170; _zonesPathBox.Top = y;
        var browseZones = new Button { Text = "Browse...", Left = 600, Top = y - 1, Width = 90 };
        browseZones.Click += (_, _) => BrowseZonesFolder();
        var saveSettings = new Button { Text = "Save paths", Left = 700, Top = y - 1, Width = 90 };
        saveSettings.Click += (_, _) => SaveSettings();
        Controls.AddRange(new Control[] { zonesLabel, _zonesPathBox, browseZones, saveSettings });
        y += 40;

        _liveReadoutLabel.Left = 12; _liveReadoutLabel.Top = y; _liveReadoutLabel.Text = "Live position: (no reading yet - waiting on Ashita addon)";
        Controls.Add(_liveReadoutLabel);
        y += 26;

        _zoneWarningLabel.Left = 12; _zoneWarningLabel.Top = y;
        Controls.Add(_zoneWarningLabel);
        y += 28;

        var zoneFileLabel = new Label { Text = "Zone file:", AutoSize = true, Left = 12, Top = y + 4 };
        _zoneFileCombo.Left = 90; _zoneFileCombo.Top = y;
        var reloadButton = new Button { Text = "Reload", Left = 400, Top = y - 1, Width = 80 };
        reloadButton.Click += (_, _) => LoadSelectedZoneFile();
        var newFateButton = new Button { Text = "New FATE...", Left = 490, Top = y - 1, Width = 100 };
        newFateButton.Click += (_, _) => OpenNewFateDialog();
        Controls.AddRange(new Control[] { zoneFileLabel, _zoneFileCombo, reloadButton, newFateButton });
        y += 34;

        const int columnHeight = 600;

        // Top|Bottom anchors so these two columns actually grow when the user
        // resizes the window taller - the settings box's inner AutoScroll panel
        // (see BuildFateSettingsBox) then has more visible height to show without
        // scrolling, including more loot grid rows.
        _fateList.Left = 12; _fateList.Top = y; _fateList.Height = columnHeight;
        _fateList.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left;
        Controls.Add(_fateList);

        // AutoScroll: the panel's content (mob/loot grids, boss warnings, etc.)
        // keeps growing as fields get added and is now taller than fits on
        // screen at a fixed height - scroll it internally instead of growing
        // the window every time, which would eventually not fit on a 1080p
        // display at all.
        _fateSettingsBox.Left = 272; _fateSettingsBox.Top = y; _fateSettingsBox.Width = 460; _fateSettingsBox.Height = columnHeight;
        _fateSettingsBox.Anchor = AnchorStyles.Top | AnchorStyles.Bottom | AnchorStyles.Left;
        var fateSettingsScroll = new Panel { Dock = DockStyle.Fill, AutoScroll = true };
        BuildFateSettingsBox(fateSettingsScroll);
        _fateSettingsBox.Controls.Add(fateSettingsScroll);
        Controls.Add(_fateSettingsBox);

        _slotList.Width = 320; _slotList.Height = 180;
        _slotList.Left = 750; _slotList.Top = y;
        _slotList.Columns.Add("Slot", 150);
        _slotList.Columns.Add("Current value", 115);
        _slotList.Columns.Add("Status", 50);
        Controls.Add(_slotList);

        _editorBox.Left = 750; _editorBox.Top = y + 190; _editorBox.Width = 320; _editorBox.Height = 210;
        BuildEditorBox();
        Controls.Add(_editorBox);

        _randomBox.Left = 750; _randomBox.Top = y + 410; _randomBox.Width = 320; _randomBox.Height = 180;
        BuildRandomBox();
        Controls.Add(_randomBox);

        _progressLabel.Left = 12; _progressLabel.Top = y + columnHeight + 10;
        _progressLabel.Anchor = AnchorStyles.Bottom | AnchorStyles.Left;
        Controls.Add(_progressLabel);

        _log.Left = 12; _log.Top = y + columnHeight + 34;
        _log.Anchor = AnchorStyles.Bottom | AnchorStyles.Left | AnchorStyles.Right;
        Controls.Add(_log);

        MinimumSize = new Size(1100, 700);
    }

    private void BuildEditorBox()
    {
        var xLabel = new Label { Text = "X", AutoSize = true, Left = 12, Top = 30 };
        _xBox.Left = 40; _xBox.Top = 26;
        var yLabel = new Label { Text = "Y", AutoSize = true, Left = 140, Top = 30 };
        _yBox.Left = 165; _yBox.Top = 26;

        var zLabel = new Label { Text = "Z", AutoSize = true, Left = 12, Top = 60 };
        _zBox.Left = 40; _zBox.Top = 56;
        _rotLabel.Left = 140; _rotLabel.Top = 60;
        _rotBox.Left = 175; _rotBox.Top = 56;
        _radiusLabel.Left = 140; _radiusLabel.Top = 60;
        _radiusBox.Left = 175; _radiusBox.Top = 56;

        var mapLabel = new Label { Text = "Map grid (e.g. I-8):", AutoSize = true, Left = 12, Top = 92 };
        _mapPosBox.Left = 140; _mapPosBox.Top = 88;

        _captureButton.Left = 12; _captureButton.Top = 130;
        _saveButton.Left = 160; _saveButton.Top = 130;

        var hint = new Label
        {
            Text = "Stand in-game, type !pos, then click\n\"Capture live pos\" here to pull it in.\nEdit the numbers if needed, then\n\"Write to file\" to save.",
            AutoSize = true,
            Left = 12,
            Top = 165,
            ForeColor = Color.DimGray,
        };

        _editorBox.Controls.AddRange(new Control[]
        {
            xLabel, _xBox, yLabel, _yBox, zLabel, _zBox, _rotLabel, _rotBox, _radiusLabel, _radiusBox,
            mapLabel, _mapPosBox, _captureButton, _saveButton, hint,
        });
    }

    private void BuildFateSettingsBox(Panel target)
    {
        var idLabel = new Label { Text = "Id", AutoSize = true, Left = 12, Top = 26 };
        _metaIdBox.Left = 35; _metaIdBox.Top = 22;
        var nameLabel = new Label { Text = "Name", AutoSize = true, Left = 200, Top = 26 };
        _metaNameBox.Left = 240; _metaNameBox.Top = 22;

        var levelLabel = new Label { Text = "Level", AutoSize = true, Left = 12, Top = 58 };
        _metaLevelBox.Left = 55; _metaLevelBox.Top = 54;
        var durationLabel = new Label { Text = "Duration (s)", AutoSize = true, Left = 110, Top = 58 };
        _metaDurationBox.Left = 190; _metaDurationBox.Top = 54;
        var progressLabel = new Label { Text = "Progress", AutoSize = true, Left = 260, Top = 58 };
        _metaProgressBox.Left = 320; _metaProgressBox.Top = 54;

        var objLabel = new Label { Text = "Objective", AutoSize = true, Left = 12, Top = 88 };
        _metaObjTypeBox.Items.AddRange(new object[] { "kill", "defend", "collect" });
        _metaObjTypeBox.Left = 80; _metaObjTypeBox.Top = 84;
        var countLabel = new Label { Text = "Count", AutoSize = true, Left = 175, Top = 88 };
        _metaObjCountBox.Left = 220; _metaObjCountBox.Top = 84;
        _metaBossStarsLabel.Left = 285; _metaBossStarsLabel.Top = 88;
        _metaBossStarsBox.Items.AddRange(new object[] { "1 *", "2 **", "3 ***" });
        _metaBossStarsBox.Left = 355; _metaBossStarsBox.Top = 84;

        _metaBossWarn1Label.Left = 12; _metaBossWarn1Label.Top = 118;
        _metaBossWarn1Box.Left = 12; _metaBossWarn1Box.Top = 134;
        _metaBossWarn2Label.Left = 12; _metaBossWarn2Label.Top = 176;
        _metaBossWarn2Box.Left = 12; _metaBossWarn2Box.Top = 192;

        var victoryLabel = new Label { Text = "Victory EXP  Gold/Silver/Bronze:", AutoSize = true, Left = 12, Top = 234 };
        _metaRVG.Left = 220; _metaRVG.Top = 230;
        _metaRVS.Left = 280; _metaRVS.Top = 230;
        _metaRVB.Left = 340; _metaRVB.Top = 230;

        var failLabel = new Label { Text = "Fail EXP        Gold/Silver/Bronze:", AutoSize = true, Left = 12, Top = 262 };
        _metaRFG.Left = 220; _metaRFG.Top = 258;
        _metaRFS.Left = 280; _metaRFS.Top = 258;
        _metaRFB.Left = 340; _metaRFB.Top = 258;

        var mobsLabel = new Label { Text = "Mobs (\"Pick...\" swaps template; count resizes spawn points):", AutoSize = true, Left = 12, Top = 288 };
        _mobsGrid.Left = 12; _mobsGrid.Top = 306;
        BuildMobsGrid();

        // Plain absolute positioning inside the AutoScroll panel (target) - the
        // nested Dock=Top/Bottom/Fill scheme tried earlier looked nicer in theory
        // but is fragile: it caused a silent startup hang once, and separately let
        // the fixed-height top+bottom blocks silently eat 100% of the box's height,
        // squeezing the Fill-docked loot grid to zero rows with no visible error.
        // Absolute Tops + a genuinely tall loot grid, scrolled via AutoScroll when
        // it doesn't fit, is simpler and has run reliably all session.
        var lootLabel = new Label { Text = "Loot - \"Pick...\" chooses an item; Tier sets its drop weight:", AutoSize = true, Left = 12, Top = 470 };
        _lootGrid.Left = 12; _lootGrid.Top = 490; _lootGrid.Height = 260;
        BuildLootGrid();

        _metaSaveButton.Left = 12; _metaSaveButton.Top = 764;
        var metaSaveNote = new Label
        {
            Text = "Position/radius aren't included - use \"Save this position\" in the\nSelected slot box (right) for those.",
            AutoSize = true, Left = 12, Top = 790, ForeColor = Color.DimGray,
        };
        _metaContextLabel.Left = 12; _metaContextLabel.Top = 822;

        target.Controls.AddRange(new Control[]
        {
            idLabel, _metaIdBox, nameLabel, _metaNameBox,
            levelLabel, _metaLevelBox, durationLabel, _metaDurationBox, progressLabel, _metaProgressBox,
            objLabel, _metaObjTypeBox, countLabel, _metaObjCountBox,
            _metaBossStarsLabel, _metaBossStarsBox,
            _metaBossWarn1Label, _metaBossWarn1Box, _metaBossWarn2Label, _metaBossWarn2Box,
            victoryLabel, _metaRVG, _metaRVS, _metaRVB,
            failLabel, _metaRFG, _metaRFS, _metaRFB,
            mobsLabel, _mobsGrid,
            lootLabel, _lootGrid,
            _metaSaveButton, metaSaveNote, _metaContextLabel,
        });

        _metaSaveButton.Click += (_, _) => SaveFateSettings();
    }

    private void BuildMobsGrid()
    {
        _mobsGrid.Columns.Add(new DataGridViewButtonColumn { Name = "Pick", HeaderText = "", Text = "Pick...", UseColumnTextForButtonValue = true, Width = 60 });
        _mobsGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "TemplateName", HeaderText = "templateName", Width = 110, ReadOnly = true });
        _mobsGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "DisplayName", HeaderText = "Display name", Width = 110 });
        _mobsGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "Count", HeaderText = "Count", Width = 45 });
        _mobsGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "TemplateZoneId", Visible = false });

        _mobsGrid.CellClick += (_, e) =>
        {
            if (e.RowIndex < 0 || _mobsGrid.Columns[e.ColumnIndex].Name != "Pick")
            {
                return;
            }

            var mobTemplates = GetMobTemplateCatalog();
            if (mobTemplates.Count == 0)
            {
                MessageBox.Show(this, "No mob template catalog found (couldn't locate/parse data/zones/*/mobs.yaml under the repo).", "Template list unavailable");
                return;
            }

            using var picker = new MobTemplatePickerForm(mobTemplates);
            if (picker.ShowDialog(this) != DialogResult.OK || picker.SelectedEntry == null)
            {
                return;
            }

            var entry = picker.SelectedEntry;
            var row = _mobsGrid.Rows[e.RowIndex];
            row.Cells["TemplateName"].Value = entry.TemplateName;
            int currentZoneId = _feed?.Latest?.Zone ?? _currentFile?.DeclaredZoneId ?? 0;
            bool crossZone = entry.ZoneId != 0 && entry.ZoneId != currentZoneId;
            row.Cells["TemplateZoneId"].Value = crossZone ? entry.ZoneId.ToString() : "";
            row.Cells["TemplateName"].ToolTipText = crossZone ? $"Borrowed from {entry.ZoneFolder} (zone {entry.ZoneId})" : "";
        };
    }

    private void BuildLootGrid()
    {
        _lootGrid.Columns.Add(new DataGridViewButtonColumn { Name = "Pick", HeaderText = "", Text = "Pick...", UseColumnTextForButtonValue = true, Width = 55 });
        var bandColumn = new DataGridViewComboBoxColumn { Name = "Band", HeaderText = "Band", Width = 95, FlatStyle = FlatStyle.Flat };
        bandColumn.Items.AddRange(LootBandLabels);
        _lootGrid.Columns.Add(bandColumn);
        _lootGrid.Columns.Add(new DataGridViewTextBoxColumn { Name = "Item", HeaderText = "Item", Width = 155, ReadOnly = true });
        var tierColumn = new DataGridViewComboBoxColumn { Name = "Tier", HeaderText = "Tier", Width = 135, FlatStyle = FlatStyle.Flat };
        tierColumn.Items.AddRange(LootTier.All.Select(t => t.Label).ToArray());
        _lootGrid.Columns.Add(tierColumn);

        _lootGrid.DefaultValuesNeeded += (_, e) =>
        {
            e.Row.Cells["Band"].Value = LootBandLabels[1];
            e.Row.Cells["Tier"].Value = LootTier.All[0].Label;
        };
        _lootGrid.DataError += (_, e) => { e.ThrowException = false; };

        _lootGrid.CurrentCellDirtyStateChanged += (_, _) =>
        {
            if (_lootGrid.IsCurrentCellDirty)
            {
                _lootGrid.CommitEdit(DataGridViewDataErrorContexts.Commit);
            }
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

        _lootGrid.CellClick += (_, e) =>
        {
            if (e.RowIndex < 0 || _lootGrid.Rows[e.RowIndex].IsNewRow || _lootGrid.Columns[e.ColumnIndex].Name != "Pick")
            {
                return;
            }

            var items = GetItemCatalog();
            if (items.Count == 0)
            {
                MessageBox.Show(this, "No item catalog found (couldn't locate/parse scripts/enum/item.lua).", "Item list unavailable");
                return;
            }

            using var picker = new ItemPickerForm(items);
            if (picker.ShowDialog(this) != DialogResult.OK || picker.SelectedName == null)
            {
                return;
            }

            _lootGrid.Rows[e.RowIndex].Cells["Item"].Value = picker.SelectedName;
        };
    }

    private void BuildRandomBox()
    {
        _randGroupLabel.Left = 12; _randGroupLabel.Top = 22; _randGroupLabel.Text = "Select a spawn point slot to enable.";

        var centerLabel = new Label { Text = "Center X/Y/Z:", AutoSize = true, Left = 12, Top = 48 };
        _randCenterX.Left = 100; _randCenterX.Top = 44;
        _randCenterY.Left = 175; _randCenterY.Top = 44;
        _randCenterZ.Left = 250; _randCenterZ.Top = 44;

        var radiusLabel = new Label { Text = "Radius:", AutoSize = true, Left = 12, Top = 78 };
        _randRadius.Left = 65; _randRadius.Top = 74;
        var countLabel = new Label { Text = "Count:", AutoSize = true, Left = 145, Top = 78 };
        _randCount.Left = 195; _randCount.Top = 74;

        _randCommandBox.Left = 12; _randCommandBox.Top = 104;
        _randCopyButton.Left = 12; _randCopyButton.Top = 130;
        _randRollButton.Left = 158; _randRollButton.Top = 130;

        _randBatchStatusLabel.Left = 12; _randBatchStatusLabel.Top = 158; _randBatchStatusLabel.Text = "No batch captured yet.";
        _randApplyButton.Left = 12; _randApplyButton.Top = 158;
        _randApplyButton.Visible = false;

        _randomBox.Controls.AddRange(new Control[]
        {
            _randGroupLabel, centerLabel, _randCenterX, _randCenterY, _randCenterZ,
            radiusLabel, _randRadius, countLabel, _randCount,
            _randCommandBox, _randCopyButton, _randRollButton, _randBatchStatusLabel, _randApplyButton,
        });

        _randCenterX.TextChanged += (_, _) => RebuildRandomCommand();
        _randCenterY.TextChanged += (_, _) => RebuildRandomCommand();
        _randCenterZ.TextChanged += (_, _) => RebuildRandomCommand();
        _randRadius.TextChanged += (_, _) => RebuildRandomCommand();
        _randCount.TextChanged += (_, _) => RebuildRandomCommand();
        _randCopyButton.Click += (_, _) => Clipboard.SetText(_randCommandBox.Text);
        _randRollButton.Click += (_, _) => RandomizeSelectedSpawn();
        _randApplyButton.Click += (_, _) => ApplyRandomBatch();
    }

    private void WireEvents()
    {
        _zoneFileCombo.SelectedIndexChanged += (_, _) => LoadSelectedZoneFile();
        _fateList.SelectedIndexChanged += (_, _) => OnFateSelected();
        _slotList.SelectedIndexChanged += (_, _) => LoadSelectedSlotIntoEditor();
        _captureButton.Click += (_, _) => CaptureLiveIntoEditor();
        _saveButton.Click += (_, _) => WriteEditorToFile();
    }

    private void BrowseLiveFile()
    {
        using var dlg = new OpenFileDialog { Filter = "live.json|live.json|All files|*.*", Title = "Select the fatepos addon's live.json" };
        if (dlg.ShowDialog(this) == DialogResult.OK)
        {
            _liveFilePathBox.Text = dlg.FileName;
            StartFeed(dlg.FileName);
        }
    }

    private void BrowseZonesFolder()
    {
        using var dlg = new FolderBrowserDialog { Description = "Select scripts/globals/fate_zones" };
        if (dlg.ShowDialog(this) == DialogResult.OK)
        {
            _zonesPathBox.Text = dlg.SelectedPath;
            PopulateZoneFiles();
        }
    }

    private void SaveSettings()
    {
        _settings.LiveFilePath = _liveFilePathBox.Text.Trim();
        _settings.FateZonesPath = _zonesPathBox.Text.Trim();
        _settings.Save();
        StartFeed(_settings.LiveFilePath);
        PopulateZoneFiles();
        Log("Settings saved.");
    }

    private void StartFeed(string path)
    {
        if (string.IsNullOrWhiteSpace(path))
        {
            return;
        }

        _feed?.Dispose();
        _feed = new PosFeed(path);
        _feed.Updated += reading => BeginInvoke(() => OnLiveReadingUpdated(reading));

        string batchPath = Path.Combine(Path.GetDirectoryName(path) ?? ".", "live_batch.json");
        _batchFeed?.Dispose();
        _batchFeed = new BatchFeed(batchPath);
        _batchFeed.Updated += points => BeginInvoke(() => OnBatchUpdated(points));
    }

    private void OnBatchUpdated(IReadOnlyList<PosReading> points)
    {
        _randBatchStatusLabel.Text = $"Batch ready: {points.Count} point(s) captured.";
        _randApplyButton.Visible = SelectedSlot()?.Kind == SlotKind.SpawnPoint;
        Log($"Received !posrandom batch of {points.Count} point(s).");
    }

    private void OnLiveReadingUpdated(PosReading reading)
    {
        _liveReadoutLabel.Text = $"Live position: X {reading.X:0.000}  Y {reading.Y:0.000}  Z {reading.Z:0.000}  Rot {reading.Rot}  Zone {reading.Zone}";
        UpdateZoneWarning(reading);
    }

    private void UpdateZoneWarning(PosReading? reading)
    {
        if (reading != null && _currentFile != null && _currentFile.DeclaredZoneId != 0 && reading.Zone != _currentFile.DeclaredZoneId)
        {
            _zoneWarningLabel.Text = $"Warning: live reading is in zone {reading.Zone}, but this file is zone {_currentFile.DeclaredZoneId}. Did you zone into the wrong place?";
        }
        else
        {
            _zoneWarningLabel.Text = "";
        }
    }

    private void PopulateZoneFiles()
    {
        if (!Directory.Exists(_zonesPathBox.Text))
        {
            return;
        }

        var files = Directory.GetFiles(_zonesPathBox.Text, "*.lua").OrderBy(f => f).ToList();
        _zoneFileCombo.Items.Clear();
        foreach (var f in files)
        {
            _zoneFileCombo.Items.Add(Path.GetFileName(f));
        }
        if (_zoneFileCombo.Items.Count > 0)
        {
            _zoneFileCombo.SelectedIndex = 0;
        }
    }

    private void LoadSelectedZoneFile()
    {
        if (_zoneFileCombo.SelectedItem is not string fileName)
        {
            return;
        }

        string fullPath = Path.Combine(_zonesPathBox.Text, fileName);
        try
        {
            _currentFile = new FateZoneFile(fullPath);
            PopulateFateList(selectId: null);
            UpdateZoneWarning(_feed?.Latest);
            Log($"Loaded {fileName} - zone {_currentFile.DeclaredZoneId}, {_currentFile.Events.Count} FATE(s), {_currentFile.Slots.Count} slots.");
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"Failed to parse {fileName}:\n{ex.Message}", "Parse error", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    /// <summary>Rebuilds the FATE list from _currentFile.Events. Re-selects the event matching selectId (or the previously-selected id) if it still exists, since events shift after a Reparse.</summary>
    private void PopulateFateList(string? selectId)
    {
        selectId ??= (_fateList.SelectedItem as FateEventInfo)?.Id;

        _fateList.Items.Clear();
        if (_currentFile == null)
        {
            return;
        }

        foreach (var e in _currentFile.Events)
        {
            _fateList.Items.Add(e);
        }

        int indexToSelect = 0;
        if (selectId != null)
        {
            for (int i = 0; i < _fateList.Items.Count; i++)
            {
                if (((FateEventInfo)_fateList.Items[i]).Id == selectId)
                {
                    indexToSelect = i;
                    break;
                }
            }
        }

        if (_fateList.Items.Count > 0)
        {
            // Setting SelectedIndex to the value it already holds does not
            // raise SelectedIndexChanged, but the FateEventInfo object at
            // that index is brand new after every Reparse() - call directly
            // so the settings panel and slot list never show stale data.
            _fateList.SelectedIndex = indexToSelect;
            OnFateSelected();
        }
        else
        {
            RefreshSlotList();
        }
    }

    private FateEventInfo? SelectedFateInfo() => _fateList.SelectedItem as FateEventInfo;

    private void OnFateSelected()
    {
        var info = SelectedFateInfo();
        if (info != null)
        {
            LoadFateSettingsIntoPanel(info);
        }
        RefreshSlotList();
    }

    private void LoadFateSettingsIntoPanel(FateEventInfo info)
    {
        _metaIdBox.Text = info.Id;
        _metaNameBox.Text = info.Name;
        _metaLevelBox.Text = info.Level.ToString();
        _metaDurationBox.Text = info.Duration.ToString();
        _metaProgressBox.Text = info.ProgressVal.ToString();
        _metaObjTypeBox.SelectedItem = info.ObjectiveType;
        if (_metaObjTypeBox.SelectedItem == null && _metaObjTypeBox.Items.Count > 0)
        {
            _metaObjTypeBox.SelectedIndex = 0;
        }
        _metaObjCountBox.Text = info.ObjectiveCount.ToString();

        _metaBossStarsLabel.Visible = _metaBossStarsBox.Visible = info.IsBoss || info.BossStarsSpan.HasValue;
        _metaBossStarsBox.SelectedIndex = Math.Clamp(info.BossStars, 1, 3) - 1;

        _metaBossWarn1Label.Visible = _metaBossWarn1Box.Visible = info.IsBoss;
        _metaBossWarn2Label.Visible = _metaBossWarn2Box.Visible = info.IsBoss;
        _metaBossWarn1Box.Text = info.BossWarning1;
        _metaBossWarn2Box.Text = info.BossWarning2;

        _metaRVG.Text = info.RewardVictoryGold.ToString();
        _metaRVS.Text = info.RewardVictorySilver.ToString();
        _metaRVB.Text = info.RewardVictoryBronze.ToString();
        _metaRFG.Text = info.RewardFailGold.ToString();
        _metaRFS.Text = info.RewardFailSilver.ToString();
        _metaRFB.Text = info.RewardFailBronze.ToString();

        _mobsGrid.Rows.Clear();
        foreach (var g in info.MobGroups)
        {
            int rowIdx = _mobsGrid.Rows.Add();
            var row = _mobsGrid.Rows[rowIdx];
            row.Cells["TemplateName"].Value = g.TemplateName;
            row.Cells["DisplayName"].Value = g.DisplayName;
            row.Cells["Count"].Value = g.Count.ToString();
            row.Cells["TemplateZoneId"].Value = g.TemplateZoneId?.ToString() ?? "";
            if (g.TemplateZoneId.HasValue)
            {
                row.Cells["TemplateName"].ToolTipText = $"Cross-zone template (zone {g.TemplateZoneId})";
            }
        }

        _lootGrid.Rows.Clear();
        foreach (var r in info.LootRows)
        {
            int bandIdx = (int)r.Band;
            bool isGuaranteed = r.Band is LootBand.VictoryGuaranteed or LootBand.FailGuaranteed;
            string tierLabel = isGuaranteed ? "" : (LootTier.All.FirstOrDefault(t => t.Weight == r.Weight)?.Label ?? LootTier.All[0].Label);
            int rowIdx = _lootGrid.Rows.Add();
            _lootGrid.Rows[rowIdx].Cells["Band"].Value = LootBandLabels[bandIdx];
            _lootGrid.Rows[rowIdx].Cells["Item"].Value = r.ItemName;
            _lootGrid.Rows[rowIdx].Cells["Tier"].Value = tierLabel;
            _lootGrid.Rows[rowIdx].Cells["Tier"].ReadOnly = isGuaranteed;
        }

        var context = new List<string>();
        if (info.ChainOnly)
        {
            context.Add("chain-only");
        }
        if (!string.IsNullOrEmpty(info.ChainOnWin))
        {
            context.Add($"chains -> {info.ChainOnWin}");
        }
        if (info.IsBoss)
        {
            context.Add($"boss {info.BossStars}-star (cooldown {info.MinCooldown}s)");
        }
        _metaContextLabel.Text = context.Count > 0 ? string.Join(", ", context) + " - not editable here" : "";
    }

    private void SaveFateSettings()
    {
        var info = SelectedFateInfo();
        if (info == null || _currentFile == null)
        {
            return;
        }

        string id = info.Id;
        string newId = _metaIdBox.Text.Trim();
        string newName = _metaNameBox.Text.Trim();

        if (string.IsNullOrWhiteSpace(newId) || string.IsNullOrWhiteSpace(newName))
        {
            MessageBox.Show(this, "Id and Name can't be empty.", "Missing fields");
            return;
        }

        if (newId != id && _currentFile.ExistingEventIds.Contains(newId))
        {
            MessageBox.Show(this, $"An event with id \"{newId}\" already exists in this file.", "Duplicate id");
            return;
        }

        try
        {
            if (newId != id)
            {
                // Renaming the id doesn't update any other event's chainOnWin in
                // this file - warn if one points here, since it would silently
                // stop chaining into this event otherwise.
                var chainedFrom = _currentFile.Events
                    .Where(e => e.Id != id && e.ChainOnWin == id)
                    .Select(e => e.Id)
                    .ToList();
                if (chainedFrom.Count > 0)
                {
                    var confirm = MessageBox.Show(this,
                        $"{string.Join(", ", chainedFrom)} chain into this event by its current id (\"{id}\"). " +
                        $"Renaming to \"{newId}\" will NOT update those automatically - you'll need to edit their chainOnWin by hand afterward. Continue?",
                        "Chain reference warning", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                    if (confirm != DialogResult.Yes)
                    {
                        return;
                    }
                }
            }

            if (newId != id || newName != info.Name)
            {
                _currentFile.ApplyEventIdentity(info, newId, newName);
                id = newId;
                info = _currentFile.Events.First(e => e.Id == id);
            }

            _currentFile.ApplyEventMetadata(
                info,
                level: ParseI(_metaLevelBox.Text),
                duration: ParseI(_metaDurationBox.Text),
                progressVal: ParseI(_metaProgressBox.Text),
                objectiveType: (string)(_metaObjTypeBox.SelectedItem ?? info.ObjectiveType),
                objectiveCount: ParseI(_metaObjCountBox.Text),
                rewardVictoryGold: ParseI(_metaRVG.Text),
                rewardVictorySilver: ParseI(_metaRVS.Text),
                rewardVictoryBronze: ParseI(_metaRVB.Text),
                rewardFailGold: ParseI(_metaRFG.Text),
                rewardFailSilver: ParseI(_metaRFS.Text),
                rewardFailBronze: ParseI(_metaRFB.Text));

            if (info.IsBoss || info.BossStarsSpan.HasValue)
            {
                _currentFile.ApplyBossStars(info, _metaBossStarsBox.SelectedIndex + 1);
                info = _currentFile.Events.First(e => e.Id == id);
            }

            if (info.IsBoss)
            {
                _currentFile.ApplyBossWarnings(info, _metaBossWarn1Box.Text.Trim(), _metaBossWarn2Box.Text.Trim());
                info = _currentFile.Events.First(e => e.Id == id);
            }

            if (!SaveMobGroupEdits(id))
            {
                // User declined a spawn-point-loss confirmation partway through the mob
                // group rows - save what already succeeded (metadata + any earlier group
                // edits) and skip loot this round; hitting Save again retries the rest.
                _currentFile.Save();
                PopulateFateList(id);
                Log($"Saved metadata for {id} (a mob group edit was cancelled - loot not saved this round).");
                return;
            }

            var freshForLoot = _currentFile.Events.First(e => e.Id == id);
            _currentFile.ApplyLoot(freshForLoot, BuildLootRowsFromGrid());

            _currentFile.Save();
            PopulateFateList(id);
            Log($"Saved settings for {id}.");
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"Couldn't save FATE settings:\n{ex.Message}", "Save failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    /// <summary>
    /// Applies each mob group row's template/name/count, refetching the group
    /// fresh after every mutation since ApplyMobGroupFields/InsertMobGroupTemplateZoneId
    /// each reparse the file (invalidating any spans captured before them).
    /// Row order matches FateMobGroup.Index 1:1 since this grid never adds/removes rows.
    /// Returns false if the user backed out of a "this will drop surveyed points" warning.
    /// </summary>
    private bool SaveMobGroupEdits(string eventId)
    {
        if (_currentFile == null)
        {
            return true;
        }

        int zoneId = _feed?.Latest?.Zone ?? _currentFile.DeclaredZoneId;

        for (int i = 0; i < _mobsGrid.Rows.Count; i++)
        {
            var row = _mobsGrid.Rows[i];
            if (row.IsNewRow)
            {
                continue;
            }

            var freshInfo = _currentFile.Events.First(e => e.Id == eventId);
            if (i >= freshInfo.MobGroups.Count)
            {
                continue;
            }

            var group = freshInfo.MobGroups[i];

            string newTemplate = Convert.ToString(row.Cells["TemplateName"].Value)?.Trim() is { Length: > 0 } t ? t : group.TemplateName;
            string newDisplay = Convert.ToString(row.Cells["DisplayName"].Value)?.Trim() is { Length: > 0 } d ? d : group.DisplayName;
            int newCount = int.TryParse(Convert.ToString(row.Cells["Count"].Value), out int c) && c > 0 ? c : group.Count;
            string tzidText = Convert.ToString(row.Cells["TemplateZoneId"].Value) ?? "";
            int? newTemplateZoneId = int.TryParse(tzidText, out int tzid) ? tzid : null;

            bool unchanged = newTemplate == group.TemplateName && newDisplay == group.DisplayName &&
                newCount == group.Count && newTemplateZoneId == group.TemplateZoneId;
            if (unchanged)
            {
                continue;
            }

            if (newCount < group.SpawnPointCount)
            {
                var confirm = MessageBox.Show(this,
                    $"Reducing \"{group.DisplayName}\" from {group.SpawnPointCount} to {newCount} will remove {group.SpawnPointCount - newCount} spawn point(s) from the end - some may already be surveyed. Continue?",
                    "Confirm spawn point removal", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
                if (confirm != DialogResult.Yes)
                {
                    return false;
                }
            }

            if (newTemplateZoneId.HasValue && !group.TemplateZoneIdSpan.HasValue)
            {
                _currentFile.InsertMobGroupTemplateZoneId(group, newTemplateZoneId.Value);
                freshInfo = _currentFile.Events.First(e => e.Id == eventId);
                group = freshInfo.MobGroups[i];
            }

            _currentFile.ApplyMobGroupFields(group, newTemplate, newTemplateZoneId, newDisplay, newCount);

            if (newCount != group.SpawnPointCount)
            {
                freshInfo = _currentFile.Events.First(e => e.Id == eventId);
                group = freshInfo.MobGroups[i];
                _currentFile.ResizeMobGroupSpawnPoints(group, newCount, zoneId);
            }
        }

        return true;
    }

    private List<LootRowSpec> BuildLootRowsFromGrid()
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
            bool isGuaranteed = band is LootBand.VictoryGuaranteed or LootBand.FailGuaranteed;
            string tierLabel = Convert.ToString(row.Cells["Tier"].Value) ?? "";
            int weight = isGuaranteed ? 0 : (LootTier.All.FirstOrDefault(t => t.Label == tierLabel)?.Weight ?? LootTier.All[0].Weight);

            rows.Add(new LootRowSpec { Band = band, ItemName = item, Weight = weight });
        }

        return rows;
    }

    private void RefreshSlotList()
    {
        _slotList.Items.Clear();
        var info = SelectedFateInfo();
        if (_currentFile == null || info == null)
        {
            _progressLabel.Text = "";
            return;
        }

        var slots = _currentFile.Slots.Where(s => s.EventId == info.Id).ToList();
        int todoCount = 0;
        foreach (var slot in slots)
        {
            var item = new ListViewItem(slot.Label) { Tag = slot };
            item.SubItems.Add(slot.DisplayValue);
            item.SubItems.Add(slot.IsPlaceholder ? "TODO" : "set");
            if (slot.IsPlaceholder)
            {
                item.ForeColor = Color.DarkRed;
                todoCount++;
            }
            _slotList.Items.Add(item);
        }

        _progressLabel.Text = $"{slots.Count - todoCount} / {slots.Count} slots surveyed for {info.Id} " +
            $"({_currentFile.Slots.Count(s => !s.IsPlaceholder)} / {_currentFile.Slots.Count} in the whole file).";
    }

    private List<MobTemplateEntry> GetMobTemplateCatalog()
    {
        string? repoRoot = MobTemplateCatalog.FindRepoRoot(_zonesPathBox.Text);
        if (repoRoot == null)
        {
            return new List<MobTemplateEntry>();
        }

        if (_mobTemplateCache != null && _mobTemplateCacheRoot == repoRoot)
        {
            return _mobTemplateCache;
        }

        try
        {
            _mobTemplateCache = MobTemplateCatalog.LoadAllTemplates(repoRoot);
            _mobTemplateCacheRoot = repoRoot;
            Log($"Loaded {_mobTemplateCache.Count} mob template(s) across all zones.");
        }
        catch (Exception ex)
        {
            Log($"Couldn't load mob template catalog: {ex.Message}");
            _mobTemplateCache = new List<MobTemplateEntry>();
        }

        return _mobTemplateCache;
    }

    private List<string> GetItemCatalog()
    {
        string? repoRoot = MobTemplateCatalog.FindRepoRoot(_zonesPathBox.Text);
        if (repoRoot == null)
        {
            return new List<string>();
        }

        if (_itemCache != null && _itemCacheRoot == repoRoot)
        {
            return _itemCache;
        }

        try
        {
            _itemCache = LootItemCatalog.LoadItemNames(repoRoot);
            _itemCacheRoot = repoRoot;
            Log($"Loaded {_itemCache.Count} item(s) for loot picking.");
        }
        catch (Exception ex)
        {
            Log($"Couldn't load item catalog: {ex.Message}");
            _itemCache = new List<string>();
        }

        return _itemCache;
    }

    private void OpenNewFateDialog()
    {
        if (_currentFile == null)
        {
            MessageBox.Show(this, "Load a zone file first.", "No zone file loaded");
            return;
        }

        var mobTemplates = GetMobTemplateCatalog();
        var items = GetItemCatalog();
        using var dlg = new NewFateForm(_feed, _currentFile.DeclaredZoneId, _currentFile.ExistingEventIds, mobTemplates, items);
        if (dlg.ShowDialog(this) != DialogResult.OK || dlg.Result == null)
        {
            return;
        }

        try
        {
            int zoneId = _feed?.Latest?.Zone ?? _currentFile.DeclaredZoneId;
            _currentFile.AppendNewEvent(dlg.Result.BuildEventText(zoneId));
            _currentFile.Save();
            PopulateFateList(dlg.Result.Id);
            Log($"Created new FATE '{dlg.Result.Id}' - {dlg.Result.Name}.");
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"Couldn't create the FATE:\n{ex.Message}", "Create failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private FateSlot? SelectedSlot() =>
        _slotList.SelectedItems.Count > 0 ? _slotList.SelectedItems[0].Tag as FateSlot : null;

    private void LoadSelectedSlotIntoEditor()
    {
        var slot = SelectedSlot();
        if (slot == null)
        {
            return;
        }

        bool isMapPos = slot.Kind == SlotKind.MapPos;
        bool isArea = slot.Kind == SlotKind.Area;
        _xBox.Enabled = _yBox.Enabled = _zBox.Enabled = !isMapPos;
        _rotBox.Enabled = slot.Kind == SlotKind.EntryPos || slot.Kind == SlotKind.SpawnPoint;
        _rotBox.Visible = _rotLabel.Visible = !isArea;
        _mapPosBox.Enabled = isMapPos;
        _radiusLabel.Visible = _radiusBox.Visible = isArea;

        if (isMapPos)
        {
            _mapPosBox.Text = slot.MapPosText ?? "";
        }
        else
        {
            _xBox.Text = slot.X.ToString("0.000");
            _yBox.Text = slot.Y.ToString("0.000");
            _zBox.Text = slot.Z.ToString("0.000");
            _rotBox.Text = slot.Rot.ToString();
            if (isArea)
            {
                _radiusBox.Text = slot.Radius.ToString("0.###");
            }
        }

        if (slot.Kind == SlotKind.SpawnPoint)
        {
            PopulateRandomDefaults(slot);
        }
        else
        {
            _randGroupLabel.Text = "Select a spawn point slot to enable.";
            foreach (Control c in _randomBox.Controls)
            {
                c.Enabled = false;
            }
            _randGroupLabel.Enabled = true;
            _randApplyButton.Visible = false;
        }
    }

    private void PopulateRandomDefaults(FateSlot spawnSlot)
    {
        foreach (Control c in _randomBox.Controls)
        {
            c.Enabled = true;
        }

        if (_currentFile == null)
        {
            return;
        }

        var siblings = _currentFile.Slots
            .Where(s => s.Kind == SlotKind.SpawnPoint && s.EventId == spawnSlot.EventId && s.MobGroupIndex == spawnSlot.MobGroupIndex)
            .ToList();
        int remaining = siblings.Count(s => s.IsPlaceholder);

        _randGroupLabel.Text = $"{spawnSlot.Label.Split(" spawn ")[0]}: {remaining} of {siblings.Count} remaining";

        var entrySlot = _currentFile.Slots.FirstOrDefault(s => s.Kind == SlotKind.EntryPos && s.EventId == spawnSlot.EventId && !s.IsPlaceholder);
        var areaSlot = _currentFile.Slots.FirstOrDefault(s => s.Kind == SlotKind.Area && s.EventId == spawnSlot.EventId);

        double cx = entrySlot?.X ?? areaSlot?.X ?? 0;
        double cy = entrySlot?.Y ?? areaSlot?.Y ?? 0;
        double cz = entrySlot?.Z ?? areaSlot?.Z ?? 0;

        _randCenterX.Text = cx.ToString("0.000");
        _randCenterY.Text = cy.ToString("0.000");
        _randCenterZ.Text = cz.ToString("0.000");
        _randRadius.Text = (areaSlot != null && areaSlot.Radius > 0 ? areaSlot.Radius : 15).ToString("0.#");
        _randCount.Text = Math.Max(remaining, 1).ToString();

        RebuildRandomCommand();
        _randApplyButton.Visible = (_batchFeed?.Latest.Count ?? 0) > 0;
    }

    private void RebuildRandomCommand()
    {
        _randCommandBox.Text = $"!posrandom {_randRadius.Text} {_randCount.Text} {_randCenterX.Text} {_randCenterY.Text} {_randCenterZ.Text}";
    }

    /// <summary>
    /// Rolls a uniformly-distributed point inside the event's Area circle
    /// (X/Z plane, Y taken from the area center) and writes it straight into
    /// the selected spawn slot. Not navmesh-validated - use the !posrandom
    /// batch when walkability matters.
    /// </summary>
    private void RandomizeSelectedSpawn()
    {
        var slot = SelectedSlot();
        if (slot == null || slot.Kind != SlotKind.SpawnPoint || _currentFile == null)
        {
            return;
        }

        var areaSlot = _currentFile.Slots.FirstOrDefault(s => s.Kind == SlotKind.Area && s.EventId == slot.EventId);
        if (areaSlot == null || areaSlot.IsPlaceholder || areaSlot.Radius <= 0)
        {
            MessageBox.Show(this, "This event's Area slot isn't set yet (needs coords and a radius above 0). Fill it in first.", "No area to randomize in");
            return;
        }

        double angle = _rng.NextDouble() * 2 * Math.PI;
        double dist = areaSlot.Radius * Math.Sqrt(_rng.NextDouble());
        double x = areaSlot.X + dist * Math.Cos(angle);
        double z = areaSlot.Z + dist * Math.Sin(angle);
        int rot = _rng.Next(0, 256);

        try
        {
            int zoneId = _currentFile.DeclaredZoneId != 0 ? _currentFile.DeclaredZoneId : (_feed?.Latest?.Zone ?? 0);
            string eventId = slot.EventId;
            string label = slot.Label;

            _currentFile.ApplySpawnPoint(slot, x, areaSlot.Y, z, rot, zoneId);
            _currentFile.Save();

            PopulateFateList(eventId);
            foreach (ListViewItem item in _slotList.Items)
            {
                if (item.Text == label)
                {
                    item.Selected = true;
                    item.EnsureVisible();
                    break;
                }
            }

            Log($"Randomized {eventId} / {label} -> {x:0.000}, {areaSlot.Y:0.000}, {z:0.000} (radius {areaSlot.Radius:0.#} from area center).");
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"Couldn't write that value:\n{ex.Message}", "Write failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private void ApplyRandomBatch()
    {
        var slot = SelectedSlot();
        if (slot == null || slot.Kind != SlotKind.SpawnPoint || _currentFile == null || _batchFeed == null)
        {
            return;
        }

        var points = _batchFeed.Latest;
        if (points.Count == 0)
        {
            MessageBox.Show(this, "No batch captured yet. Run the !posrandom command in-game first.", "No batch");
            return;
        }

        int zoneId = points[0].Zone;
        var tuples = points.Select(p => (p.X, p.Y, p.Z, p.Rot)).ToList();
        int applied = _currentFile.FillGroupSpawnPoints(slot.EventId, slot.MobGroupIndex, tuples, zoneId);

        PopulateFateList(slot.EventId);
        Log($"Applied {applied} of {points.Count} random point(s) to {slot.EventId} group {slot.MobGroupIndex}.");

        if (applied < points.Count)
        {
            Log($"{points.Count - applied} extra point(s) in the batch were unused - that mob group's slots are now full.");
        }
    }

    private void CaptureLiveIntoEditor()
    {
        var slot = SelectedSlot();
        if (slot == null)
        {
            MessageBox.Show(this, "Select a slot in the list first.", "No slot selected");
            return;
        }
        if (slot.Kind == SlotKind.MapPos)
        {
            MessageBox.Show(this, "Map grid reference isn't captured automatically - read it off your in-game map and type it in.", "Manual field");
            return;
        }

        var reading = _feed?.Latest;
        if (reading == null)
        {
            MessageBox.Show(this, "No live position yet. Stand in-game and type !pos.", "No reading");
            return;
        }
        if (reading.Age.TotalSeconds > 30)
        {
            var confirm = MessageBox.Show(this,
                $"Last reading is {reading.Age.TotalSeconds:0}s old. Use it anyway?",
                "Stale reading", MessageBoxButtons.YesNo, MessageBoxIcon.Warning);
            if (confirm != DialogResult.Yes)
            {
                return;
            }
        }

        _xBox.Text = reading.X.ToString("0.000");
        _yBox.Text = reading.Y.ToString("0.000");
        _zBox.Text = reading.Z.ToString("0.000");
        if (_rotBox.Enabled)
        {
            _rotBox.Text = reading.Rot.ToString();
        }
    }

    private void WriteEditorToFile()
    {
        var slot = SelectedSlot();
        if (slot == null || _currentFile == null)
        {
            return;
        }

        try
        {
            int zoneId = _feed?.Latest?.Zone ?? _currentFile.DeclaredZoneId;

            switch (slot.Kind)
            {
                case SlotKind.MapPos:
                    _currentFile.ApplyMapPos(slot, _mapPosBox.Text.Trim());
                    break;
                case SlotKind.Area:
                    _currentFile.ApplyAreaPos(slot, ParseD(_xBox.Text), ParseD(_yBox.Text), ParseD(_zBox.Text), ParseD(_radiusBox.Text));
                    break;
                case SlotKind.EntryPos:
                    _currentFile.ApplyEntryPos(slot, ParseD(_xBox.Text), ParseD(_yBox.Text), ParseD(_zBox.Text), ParseI(_rotBox.Text), zoneId);
                    break;
                case SlotKind.SpawnPoint:
                    _currentFile.ApplySpawnPoint(slot, ParseD(_xBox.Text), ParseD(_yBox.Text), ParseD(_zBox.Text), ParseI(_rotBox.Text), zoneId);
                    break;
            }

            _currentFile.Save();
            PopulateFateList(slot.EventId);
            Log($"Wrote {slot.EventId} / {slot.Label} -> {slot.DisplayValue}");
        }
        catch (Exception ex)
        {
            MessageBox.Show(this, $"Couldn't write that value:\n{ex.Message}", "Write failed", MessageBoxButtons.OK, MessageBoxIcon.Error);
        }
    }

    private static double ParseD(string s) => double.Parse(string.IsNullOrWhiteSpace(s) ? "0" : s, System.Globalization.CultureInfo.InvariantCulture);
    private static int ParseI(string s) => int.Parse(string.IsNullOrWhiteSpace(s) ? "0" : s, System.Globalization.CultureInfo.InvariantCulture);

    private void Log(string message)
    {
        _log.Items.Add($"[{DateTime.Now:HH:mm:ss}] {message}");
        _log.TopIndex = _log.Items.Count - 1;
    }
}
