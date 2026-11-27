SET SQL_MODE="NO_AUTO_VALUE_ON_ZERO";

/*!40101 SET @OLD_CHARACTER_SET_CLIENT=@@CHARACTER_SET_CLIENT */;
/*!40101 SET @OLD_CHARACTER_SET_RESULTS=@@CHARACTER_SET_RESULTS */;
/*!40101 SET @OLD_COLLATION_CONNECTION=@@COLLATION_CONNECTION */;
/*!40101 SET NAMES utf8 */;

--
-- Storylines (scripts/globals/worldbots_story.lua, src/map/utils/botstory.h):
-- what world bots remember about each other, what they want, the arcs they
-- live through, and the day's recap the website shows.
--
-- world_bot_story_memory - one bot's memory of something, with why:
--   kind   - 1 person (ref = charid), 2 zone (zone id), 3 job (job id),
--            4 item (item id), 5 linkshell (linkshell number)
--   tag    - what it remembers: mentor, saved_me, bad_party, died_here, fun...
--   weight - how strongly (decays slowly; gone at ~0)
--   log_id - the world_bot_log line that caused it (the "why")
--
-- world_bot_story_desires - a want beyond its current goal:
--   kind   - main_job, item, join_ls, help, avenge...
--   target - what it wants (a job abbreviation, an item id, a charid...)
--
-- world_bot_story_threads - a storyline: a cast, a stage, an outcome. Its
-- beats are world_bot_log lines (category 'story', data.thread = id).
--
-- world_bot_story_daily - "Today's events": one written recap per bot per
-- day at most (tools/web_creator/storylines.py).
--

CREATE TABLE IF NOT EXISTS `world_bot_story_memory` (
  `charid` int(10) unsigned    NOT NULL,
  `kind`   tinyint(3) unsigned NOT NULL,
  `ref`    int(10) unsigned    NOT NULL,
  `tag`    varchar(24)         NOT NULL,
  `weight` float               NOT NULL DEFAULT 0,
  `ts`     int(10) unsigned    NOT NULL DEFAULT 0,
  `log_id` bigint(20) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`charid`, `kind`, `ref`, `tag`),
  KEY `kind_ref` (`kind`, `ref`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `world_bot_story_desires` (
  `charid`   int(10) unsigned NOT NULL,
  `kind`     varchar(16)      NOT NULL,
  `target`   varchar(48)      NOT NULL,
  `strength` float            NOT NULL DEFAULT 0,
  `since`    int(10) unsigned NOT NULL DEFAULT 0,
  `updated`  int(10) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`charid`, `kind`, `target`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `world_bot_story_threads` (
  `id`      int(10) unsigned NOT NULL AUTO_INCREMENT,
  `kind`    varchar(24)      NOT NULL,
  `owner`   int(10) unsigned NOT NULL,
  `cast`    varchar(255)     NOT NULL DEFAULT '',
  `stage`   varchar(24)      NOT NULL DEFAULT '',
  `title`   varchar(160)     NOT NULL DEFAULT '',
  `data`    text             NOT NULL,
  `started` int(10) unsigned NOT NULL DEFAULT 0,
  `updated` int(10) unsigned NOT NULL DEFAULT 0,
  `ended`   int(10) unsigned NOT NULL DEFAULT 0,
  `outcome` varchar(64)      NOT NULL DEFAULT '',
  PRIMARY KEY (`id`),
  KEY `owner_ended` (`owner`, `ended`),
  KEY `updated` (`updated`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

CREATE TABLE IF NOT EXISTS `world_bot_story_daily` (
  `charid` int(10) unsigned NOT NULL,
  `day`    date             NOT NULL,
  `title`  varchar(80)      NOT NULL DEFAULT '',
  `text`   text             NOT NULL,
  `beats`  smallint(5) unsigned NOT NULL DEFAULT 0,
  `model`  varchar(48)      NOT NULL DEFAULT '',
  `ts`     int(10) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`charid`, `day`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

/*!40101 SET CHARACTER_SET_CLIENT=@OLD_CHARACTER_SET_CLIENT */;
/*!40101 SET CHARACTER_SET_RESULTS=@OLD_CHARACTER_SET_RESULTS */;
/*!40101 SET COLLATION_CONNECTION=@OLD_COLLATION_CONNECTION */;
