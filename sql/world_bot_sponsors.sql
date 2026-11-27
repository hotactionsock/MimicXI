SET SQL_MODE="NO_AUTO_VALUE_ON_ZERO";

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
/*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
/*!40101 SET NAMES utf8 */;

--
-- World bot sponsors (tools/web_creator/sponsors.py): accounts that direct
-- world bots - granted by an admin, or created by the account itself (kind) -
-- up to BOTS_PER_ACCOUNT per account, one sponsor per bot.
-- The website also creates these tables itself if they're missing.
--

DROP TABLE IF EXISTS `world_bot_sponsors`;
CREATE TABLE IF NOT EXISTS `world_bot_sponsors` (
  `accid`      int(10) unsigned NOT NULL,
  `charid`     int(10) unsigned NOT NULL,
  `granted_by` varchar(32)      NOT NULL DEFAULT '',
  `granted_at` int(10) unsigned NOT NULL,
  `kind`       varchar(8)       NOT NULL DEFAULT 'granted',
  PRIMARY KEY (`charid`),
  KEY `accid` (`accid`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

--
-- What sponsors (and admins) did, shown on the bot's page. command_id points
-- at the world_bot_commands row the map server ran (0 = saved only).
--

DROP TABLE IF EXISTS `world_bot_sponsor_actions`;
CREATE TABLE IF NOT EXISTS `world_bot_sponsor_actions` (
  `id`         int(10) unsigned NOT NULL AUTO_INCREMENT,
  `ts`         int(10) unsigned NOT NULL,
  `accid`      int(10) unsigned NOT NULL,
  `account`    varchar(32)      NOT NULL DEFAULT '',
  `charid`     int(10) unsigned NOT NULL,
  `action`     varchar(16)      NOT NULL,
  `detail`     varchar(255)     NOT NULL DEFAULT '',
  `command_id` int(10) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`id`),
  KEY `charid` (`charid`, `id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
/*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
/*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
