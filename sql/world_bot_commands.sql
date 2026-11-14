SET SQL_MODE="NO_AUTO_VALUE_ON_ZERO";

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
/*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
/*!40101 SET NAMES utf8 */;

--
-- Structure de la table `world_bot_commands`
--
-- The world bot console (see src/map/utils/botconsole.h): !worldbot commands
-- queued from outside the game - the website's GM console - for the map
-- server to run, with what they printed.
--   created  - Unix time it was queued
--   source   - who queued it (website account name)
--   command  - the !worldbot arguments ("online all", "population", ...)
--   status   - pending -> running -> done | failed. Pending commands older
--              than 10 minutes expire (failed) instead of running late.
--   started, finished - Unix times (0 = not yet)
--   output   - every line the command printed
-- The map server creates this table itself if it's missing, and so does the
-- website. Finished rows are pruned after 30 days.
--

DROP TABLE IF EXISTS `world_bot_commands`;
CREATE TABLE IF NOT EXISTS `world_bot_commands` (
  `id`       int(10) unsigned    NOT NULL AUTO_INCREMENT,
  `created`  int(10) unsigned    NOT NULL,
  `source`   varchar(32)         NOT NULL DEFAULT '',
  `command`  varchar(255)        NOT NULL,
  `status`   varchar(8)          NOT NULL DEFAULT 'pending',
  `started`  int(10) unsigned    NOT NULL DEFAULT 0,
  `finished` int(10) unsigned    NOT NULL DEFAULT 0,
  `output`   text                NULL,
  PRIMARY KEY (`id`),
  KEY `status` (`status`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;

/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
/*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
/*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
