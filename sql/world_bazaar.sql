-- The augmented bazaar: a market for augmented gear (it can't go on the
-- Auction House - the AH keeps no augments). Bots and players list pieces;
-- the listed item waits here, its exact bytes (augments, signature) kept in
-- `extra`, until sold, withdrawn or expired. See src/map/utils/botauction.cpp
-- (bazaar section), scripts/globals/worldbots_bazaar.lua and the website's
-- bazaar page.

CREATE TABLE IF NOT EXISTS `world_bazaar_listings` (
  `id`          int(10) unsigned NOT NULL AUTO_INCREMENT,
  `seller`      int(10) unsigned NOT NULL,
  `seller_name` varchar(15) NOT NULL DEFAULT '',
  `seller_bot`  tinyint(1) unsigned NOT NULL DEFAULT 0,
  `itemid`      smallint(5) unsigned NOT NULL,
  `extra`       tinyblob,
  `finder`      varchar(15) NOT NULL DEFAULT '',   -- the signature: who found it
  `price`       int(10) unsigned NOT NULL,
  `listed_at`   int(10) unsigned NOT NULL,
  `status`      tinyint(1) unsigned NOT NULL DEFAULT 0, -- 0 listed, 1 sold, 2 withdrawn, 3 expired
  `buyer`       int(10) unsigned NOT NULL DEFAULT 0,
  `buyer_name`  varchar(15) NOT NULL DEFAULT '',
  `closed_at`   int(10) unsigned NOT NULL DEFAULT 0,
  `junk`        tinyint(1) unsigned NOT NULL DEFAULT 0,  -- listed because its sponsor marked it junk
  PRIMARY KEY (`id`),
  KEY `status_item` (`status`, `itemid`),
  KEY `seller` (`seller`, `status`),
  KEY `buyer` (`buyer`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;

-- A sponsor asking its bot to buy: a particular listing, or (listing 0) any
-- listing of that item - up to max_price.
CREATE TABLE IF NOT EXISTS `world_bazaar_requests` (
  `id`         int(10) unsigned NOT NULL AUTO_INCREMENT,
  `charid`     int(10) unsigned NOT NULL,          -- the bot
  `listing`    int(10) unsigned NOT NULL DEFAULT 0,
  `itemid`     smallint(5) unsigned NOT NULL DEFAULT 0,
  `max_price`  int(10) unsigned NOT NULL,
  `requested_by` varchar(32) NOT NULL DEFAULT '',
  `created_at` int(10) unsigned NOT NULL,
  `status`     tinyint(1) unsigned NOT NULL DEFAULT 0, -- 0 waiting, 1 bought, 2 cancelled, 3 gone (sold to someone else)
  `note`       varchar(80) NOT NULL DEFAULT '',     -- why it hasn't bought yet ("short of gil"...)
  `closed_at`  int(10) unsigned NOT NULL DEFAULT 0,
  PRIMARY KEY (`id`),
  KEY `charid` (`charid`, `status`),
  KEY `listing` (`listing`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
