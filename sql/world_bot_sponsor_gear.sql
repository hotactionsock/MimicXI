SET SQL_MODE="NO_AUTO_VALUE_ON_ZERO";

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
/*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
/*!40101 SET NAMES utf8 */;

--
-- A sponsor's say over a world bot's things (tools/web_creator/sponsors.py,
-- read by src/map/utils/botinventory.cpp - sponsor prefs).
--
-- Item tags: 1 = junk (sold - on the Auction House when that pays more than a
-- vendor, else to a vendor; straight to a vendor when its listings are full),
-- 2 = do not remove (never sold, listed or thrown away).
--

DROP TABLE IF EXISTS `world_bot_item_tags`;
CREATE TABLE IF NOT EXISTS `world_bot_item_tags` (
  `charid` int(10) unsigned    NOT NULL,
  `itemid` smallint(5) unsigned NOT NULL,
  `tag`    tinyint(3) unsigned  NOT NULL,
  PRIMARY KEY (`charid`, `itemid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

--
-- Gear sets a sponsor picked: per job and set (idle, engaged = TP, ws,
-- precast, cure, nuke, enfeeble, weapons), the item for an equip slot
-- (SLOTTYPE: 0 main .. 15 back). Slots left out are the bot's own choice.
-- Items in a set are never sold, listed or thrown away.
--

DROP TABLE IF EXISTS `world_bot_gearsets`;
CREATE TABLE IF NOT EXISTS `world_bot_gearsets` (
  `charid`  int(10) unsigned     NOT NULL,
  `job`     tinyint(3) unsigned  NOT NULL,
  `setname` varchar(12)          NOT NULL,
  `slot`    tinyint(3) unsigned  NOT NULL,
  `itemid`  smallint(5) unsigned NOT NULL,
  PRIMARY KEY (`charid`, `job`, `setname`, `slot`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
/*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
/*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
