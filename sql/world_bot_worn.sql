-- Gear a world bot has worn (kind 0) or planned into a set (kind 1) at least
-- once: the gear log notes a piece the first time only (botinventory.cpp
-- firstTimeGear), not every time the planner puts it back on.
CREATE TABLE IF NOT EXISTS `world_bot_worn` (
  `charid` int(10) unsigned NOT NULL,
  `itemid` smallint(5) unsigned NOT NULL,
  `kind`   tinyint(1) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`charid`, `itemid`, `kind`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
