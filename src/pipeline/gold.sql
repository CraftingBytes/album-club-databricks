-- Gold: a star schema over the silver tables, plus aggregates the dashboard reads directly.
-- Albums only: playlist ratings and favorites stay in silver. Album averages include guests.

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.dim_person
(
  person STRING COMMENT "First name and last initial, like Bill R. How people are named everywhere.",
  first_name STRING,
  last_initial STRING,
  role STRING COMMENT "member or guest."
)
COMMENT "Members and guests."
AS SELECT person, first_name, last_initial, role
FROM silver_people;

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.dim_album
(
  listen_id STRING COMMENT "Album listen key: the week and listen number, like W162-1.",
  label STRING COMMENT "Artist - Album, the way to show an album.",
  artist STRING COMMENT "Artist as the club wrote it.",
  album STRING COMMENT "Album title as the club wrote it.",
  year INT COMMENT "Year of the original release.",
  decade BIGINT COMMENT "Decade of the original release, like 1970.",
  genres ARRAY<STRING> COMMENT "MusicBrainz genre tags, most popular first, like progressive rock or pop rock.",
  list_number INT COMMENT "Position in 1001 Albums You Must Hear Before You Die, if it is on the list.",
  week INT COMMENT "Meeting number. Higher is more recent.",
  meeting_date DATE COMMENT "Date of the meeting where the club listened to it.",
  selection_method STRING COMMENT "How the album was picked: 1001 Albums list, Democratic (a vote), Democratic to Autocratic, or Autocratic (one person chose).",
  musicbrainz_artist STRING COMMENT "Artist as MusicBrainz names it.",
  musicbrainz_title STRING COMMENT "Album title as MusicBrainz names it.",
  spotify_album_id STRING COMMENT "Spotify ID of the edition the club played.",
  spotify_album STRING COMMENT "Spotify title of that edition."
)
COMMENT "One row per album listen: names as the club wrote them, the meeting, and what enrichment found."
AS SELECT
  l.listen_id,
  concat_ws(' - ', l.artist, l.album) AS label,
  l.artist,
  l.album,
  l.year,
  floor(l.year / 10) * 10 AS decade,
  m.genres,
  m.list_number,
  l.week,
  mt.meeting_date,
  l.selection_method,
  m.original_artist AS musicbrainz_artist,
  m.original_title AS musicbrainz_title,
  m.spotify_album_id,
  m.spotify_album
FROM silver_listens l
JOIN silver_meetings mt USING (week)
LEFT JOIN silver_album_matches m USING (listen_id)
WHERE l.listen = 'album';

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.dim_track
(
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  position INT COMMENT "Track order across the whole album, starting at 1.",
  disc INT COMMENT "Disc number.",
  track INT COMMENT "Track number on its disc.",
  title STRING COMMENT "Track title without remaster or mono/stereo notes.",
  spotify_title STRING COMMENT "Track title as Spotify has it.",
  on_original_album BOOLEAN COMMENT "False for bonus tracks that were not on the original release.",
  duration_ms BIGINT COMMENT "Track length in milliseconds."
)
COMMENT "The tracks of each album's Spotify edition, in order."
AS SELECT
  t.listen_id,
  t.position,
  t.disc,
  t.track,
  -- without Spotify's remaster and mono/stereo notes, as enrichment compares them:
  -- "Dreams - 2004 Remaster" -> "Dreams"
  regexp_replace(
    regexp_replace(t.title, '(?i)\\s-\\s[^-]*\\b(remaster(ed)?|mono|stereo)\\b.*$', ''),
    '(?i)\\s*[(\\[][^)\\]]*\\b(remaster(ed)?|mono|stereo)\\b[^)\\]]*[)\\]]', ''
  ) AS title,
  t.title AS spotify_title,
  t.on_original_album,
  t.duration_ms
FROM silver_tracks t
LEFT SEMI JOIN ${album_club.gold_schema}.dim_album a USING (listen_id);

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.fact_ratings
(
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  person STRING COMMENT "Who rated it; joins to dim_person.",
  rating DOUBLE COMMENT "Rating from 0 to 10. Decimals are allowed."
)
COMMENT "One row per person per album they rated."
AS SELECT r.listen_id, r.person, r.rating
FROM silver_ratings r
LEFT SEMI JOIN ${album_club.gold_schema}.dim_album a USING (listen_id)
WHERE r.rating IS NOT NULL;

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.fact_track_picks
(
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  person STRING COMMENT "Whose pick it is; joins to dim_person.",
  position INT COMMENT "The track; joins to dim_track with listen_id.",
  rank INT COMMENT "1 is the person's top favorite on that album. Null when the track is liked without a rank, or not liked.",
  liked BOOLEAN COMMENT "True if the person liked the track, ranked or not. False if they said they did not."
)
COMMENT "Each person's opinion of a track: ranked (rank 1 is their top favorite), liked, or not liked."
AS SELECT p.listen_id, p.person, p.position, p.rank, p.liked
FROM silver_track_picks p
LEFT SEMI JOIN ${album_club.gold_schema}.dim_album a USING (listen_id)
WHERE p.position IS NOT NULL;

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.agg_album_ratings
(
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  average_rating DOUBLE COMMENT "Average rating, guests included, to 2 decimal places.",
  raters BIGINT COMMENT "How many people rated it."
)
COMMENT "Each album's club average, guests included."
AS SELECT listen_id, round(avg(rating), 2) AS average_rating, count(*) AS raters
FROM ${album_club.gold_schema}.fact_ratings
GROUP BY listen_id;

-- The aggregates below have a row for each person and one for 'Club', everyone together,
-- so the dashboard can show either with the same query.

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.agg_album_rankings
(
  person STRING COMMENT "A person, or Club for the album averages.",
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  rating DOUBLE COMMENT "The person's rating, or the club average.",
  rank INT COMMENT "1 is their highest rated. Ties share a rank."
)
COMMENT "Each person's albums ranked by their rating, and the club's by album average. Ties share a rank."
AS WITH ratings AS (
  SELECT person, listen_id, rating FROM ${album_club.gold_schema}.fact_ratings
  UNION ALL
  SELECT 'Club', listen_id, average_rating FROM ${album_club.gold_schema}.agg_album_ratings
)
SELECT person, listen_id, rating, rank() OVER (PARTITION BY person ORDER BY rating DESC) AS rank
FROM ratings;

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.agg_person_ratings
(
  person STRING COMMENT "A person, or Club for everyone together.",
  average_rating DOUBLE COMMENT "Average rating to 2 decimal places.",
  albums_rated BIGINT COMMENT "How many albums it is based on."
)
COMMENT "Each person's average rating and how many albums they've rated, and the club's."
AS SELECT
  coalesce(person, 'Club') AS person,
  round(avg(rating), 2) AS average_rating,
  count(DISTINCT listen_id) AS albums_rated
FROM ${album_club.gold_schema}.fact_ratings
GROUP BY GROUPING SETS ((person), ());

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.agg_person_decades
(
  person STRING COMMENT "A person, or Club for everyone together.",
  decade BIGINT COMMENT "Decade of the original release, like 1970.",
  average_rating DOUBLE COMMENT "Average rating to 2 decimal places.",
  albums_rated BIGINT COMMENT "How many albums it is based on."
)
COMMENT "Each person's average rating for albums from each decade, and the club's."
AS SELECT
  coalesce(r.person, 'Club') AS person,
  a.decade,
  round(avg(r.rating), 2) AS average_rating,
  count(DISTINCT r.listen_id) AS albums_rated
FROM ${album_club.gold_schema}.fact_ratings r
JOIN ${album_club.gold_schema}.dim_album a USING (listen_id)
GROUP BY GROUPING SETS ((r.person, a.decade), (a.decade));

CREATE MATERIALIZED VIEW ${album_club.gold_schema}.agg_unrated_albums
(
  person STRING COMMENT "A member.",
  listen_id STRING COMMENT "An album listen they have not rated; joins to dim_album."
)
COMMENT "Albums each member hasn't rated yet."
AS SELECT p.person, a.listen_id
FROM ${album_club.gold_schema}.dim_person p
CROSS JOIN ${album_club.gold_schema}.dim_album a
LEFT ANTI JOIN ${album_club.gold_schema}.fact_ratings r ON r.person = p.person AND r.listen_id = a.listen_id
WHERE p.role = 'member';
