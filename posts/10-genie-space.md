# Album Club on Databricks, Part 10: Asking Genie

The dashboard from part 6 shows each person's top 10, their averages by decade and the albums
they haven't rated, the questions I thought of when I built it. Anything else, like who in the
club likes metal, which albums two of us disagree on most, or everyone's favorite song on *Abbey
Road*, means writing a new SQL query.

Genie is Databricks' way to ask questions about your data in plain English. A Genie space is
where you set it up: you pick the tables it can query and tell it about them with descriptions,
instructions and example queries. Then anyone with access asks a question in a chat, and Genie
writes the SQL, runs it on a SQL warehouse and answers with the results and the query it ran.
This post sets one up on the gold tables, deployed by the bundle like everything else, and opens
it to the club.

The code for this post is tagged `post-10` in
[CraftingBytes/album-club-databricks](https://github.com/CraftingBytes/album-club-databricks).

## Genie asks with your permissions

In part 6 the members got into the dashboard without any access to the data. It's published
with embedded credentials, so every query runs as the service principal that published it.

Genie doesn't work that way. The space embeds the author's credentials for the SQL warehouse,
so members don't need permission to use the warehouse, but every query reads the data as the
person who asked. A member with no `SELECT` on the gold tables gets nothing back.

That was a problem with gold where it was. It shared the `album_club` schema with bronze, and
bronze has everyone's full names, so the only grant on that schema is mine. I could grant
`SELECT` on each gold table instead, but a bundle can't declare grants on tables a pipeline
creates, so a job would have to run the `GRANT`s after every refresh. It's simpler to give gold
its own schema, with one grant the bundle can declare.

## A schema for gold

The new schema is one more bundle resource, and its grant goes to everyone:

```yaml
    album_club_gold:
      catalog_name: ${var.catalog}
      name: album_club_gold
      comment: The gold tables the dashboard and Genie space read. No full names, so club members can query it.
      grants:
        - principal: account users
          privileges: [USE_SCHEMA, SELECT]
```

The pipeline keeps `album_club` as its default schema, and a pipeline can write a table to
another schema in the same catalog by putting the schema in the table's name. The schema's name
is different in dev and prod, so it goes into the pipeline's configuration:

```yaml
      configuration:
        album_club.gold_schema: ${resources.schemas.album_club_gold.name}
```

SQL in the pipeline can use any configuration value as `${key}`, so every gold table in
`gold.sql` gets that prefix, both where it's created and wherever another gold table reads it:

```sql
CREATE MATERIALIZED VIEW ${album_club.gold_schema}.fact_ratings
COMMENT "One row per person per album they rated."
AS SELECT r.listen_id, r.person, r.rating
FROM silver_ratings r
LEFT SEMI JOIN ${album_club.gold_schema}.dim_album a USING (listen_id)
WHERE r.rating IS NOT NULL;
```

`silver_ratings` has no prefix, so it still comes from `album_club`. Two other things read gold.
The dashboard's `dataset_schema` now points at `album_club_gold`, and the ratings app, which
reads `dim_album` for its list of meetings, gets the gold schema's name as an environment
variable and runs that one query there.

After the first run in dev, all ten gold tables were in the new schema, and the old copies were
still in `album_club`, still listed as belonging to the pipeline. Removing a table from a
pipeline's code doesn't drop it. I dropped the old ones with `DROP MATERIALIZED VIEW`.

The first deploy also failed partway, on the app. I think it's because the app's resources
include `SELECT` on `dim_album`, and that now named a table the pipeline hadn't created yet.
After the pipeline ran, the same deploy went through.

## The space as a bundle resource

The CLI I'm on, 1.24, has a `genie_spaces` resource. A space's contents (its tables,
instructions and examples) are one JSON document called `serialized_space`. The resource can
read it from a `.geniespace.json` file, and `databricks bundle generate genie-space` will pull
one out of a space built in the UI.

The file has the same problem the dashboard's JSON had in part 6. Every table is named in full,
like `workspace.album_club_gold.dim_album`, and dev's schema is
`dev_scott_album_club_gold`. A dashboard has `dataset_catalog` and `dataset_schema` to fix that.
A Genie space doesn't, but `serialized_space` can also be written in the YAML, and the bundle
fills in variables there like anywhere else:

```yaml
resources:
  genie_spaces:
    album_club_genie:
      title: Album club
      description: Ask about the club's albums and ratings in plain English.
      warehouse_id: ${var.warehouse_id}
      serialized_space:
        version: 2
        data_sources:
          tables:
            - identifier: ${var.catalog}.${resources.schemas.album_club_gold.name}.dim_album
              column_configs:
                - column_name: album
                  enable_entity_matching: true
            ...
```

Genie is strict about this document. Every instruction, example and sample question needs an ID
that's a 32-character lowercase hex string, and every list has to be sorted already, tables by
name and everything else by ID. The docs have a one-line Python command that makes
time-ordered IDs, so IDs made one after another are already in order.

The space only gets the five star-schema tables: `dim_person`, `dim_album`, `dim_track`,
`fact_ratings` and `fact_track_picks`. The `agg_` tables are built for the dashboard, and three
of them have extra rows where the person is `Club`, for the dashboard's Club view. Genie would
take that as a twelfth person.

Members get to ask questions through the prod target, the same way they got the dashboard:

```yaml
      genie_spaces:
        album_club_genie:
          permissions:
            - group_name: users
              level: CAN_RUN
```

## Teaching it about the club

Genie reads the table and column comments in Unity Catalog. The gold tables have had comments
since part 6, but their columns never did, so the first change went in `gold.sql`, not the
space. Each materialized view now lists its columns with a type and a comment:

```sql
CREATE MATERIALIZED VIEW ${album_club.gold_schema}.fact_ratings
(
  listen_id STRING COMMENT "The album listen; joins to dim_album.",
  person STRING COMMENT "Who rated it; joins to dim_person.",
  rating DOUBLE COMMENT "Rating from 0 to 10. Decimals are allowed."
)
COMMENT "One row per person per album they rated."
AS SELECT r.listen_id, r.person, r.rating
```

The type is required. My first try had only names and comments, the pipeline ran without an
error, and no comments showed up. The docs say a column comment without a type is skipped. With
the types in, the next refresh added them, and now they show in Catalog Explorer for anyone
looking at gold, not only in Genie.

The space adds three things on top of that. The first is entity matching on `person`, `artist`,
`album` and track `title`, which lets Genie match "rumours" to *Rumours*.

The second is join specs. Without them Genie has to guess how the tables relate. Each one is a
pair of tables, the condition, and how many rows can match on each side:

```yaml
            - id: 01f1ec13bd3d13e798ae9cb4c6588548
              left:
                identifier: ${var.catalog}.${resources.schemas.album_club_gold.name}.fact_ratings
                alias: fact_ratings
              right:
                identifier: ${var.catalog}.${resources.schemas.album_club_gold.name}.dim_album
                alias: dim_album
              sql: ["`fact_ratings`.`listen_id` = `dim_album`.`listen_id`", "--rt=FROM_RELATIONSHIP_TYPE_MANY_TO_ONE--"]
```

The third is instructions in plain English, plus a few example questions with the SQL that
answers them. A space gets one block of text instructions. Mine says what the club is, that
"the club" means every rating with guests included, that questions about people only count
members unless they ask about guests, how to name people and albums, and to round to two
decimal places. The rest came from trying it.

## Trying it

The CLI has `databricks genie ask`, but it doesn't take a space. To test the space I used the
Python SDK's `start_conversation_and_wait`, which takes the space's ID and a question and returns
the SQL Genie wrote and the answer.

Before giving the space any examples I ran the SQL I meant to use for them. The first try at
"who rates 70s prog highest?" matched any genre tag with "progressive" in it, which picked up
Marvin Gaye's *What's Goin' On* ("progressive soul") and Devo's *Q: Are We Not Men? A: We Are
Devo!* ("progressive"). Exact tags work better, so prog means the `progressive rock` tag. That
turns 70s prog into three Pink Floyd albums, and I'm the club's biggest fan:

```text
Scott R      7.93  3
Charlotte R  7.82  3
Bill R       7.67  3
Linda L      7.3   3
Julia R      7.1   3
Bill L       6.92  3
Chantal R    6.33  3
```

The favorite-song example had a bigger problem. On *Rumours*, 11 people liked "Gold Dust Woman",
and only 7 people rated the album. We played the standard edition, but the pipeline matched
*Rumours (Super Deluxe)*, which has the song five times, as live versions and demos. Grouping by
title added them all together. On top of that, someone who liked every track on an album gets a
row for every track, bonus discs included. Counting only `on_original_album` tracks, and
grouping by position as well as title, brings it back to the 11 songs on the record. That went
into the instructions too, since it applies to any album with bonus tracks.

*Rumours* itself got the same fix as *Night Visions* in part 5: an entry in `album_overrides`
that pins week 43 to the standard edition on Spotify.

With the examples in, the space answered the example questions with the example SQL. Then I
asked it questions it had no example for:

- "What's the club's favorite song on *Abbey Road*?" used the original-album rule on its own.
  "Come Together" and "Something" tie at five people each, and "Come Together" wins on top
  picks, three to one.
- "Who likes metal the most?" matched only the tag `metal`, four albums, and missed the seven
  tagged `heavy metal`. Exact tags were too strict after all. The instruction now says a genre
  matches a tag that is the genre or ends with it, so metal matches `heavy metal` and
  `glam metal`, and jazz matches `cool jazz` but not `jazz pop`. Prog stays `progressive rock`.
  Asked again, metal covered 12 albums.

Each change to the space was a deploy, and the next question showed whether it worked.

## Prod

The first deploy to prod failed the way the first one in dev did, and on one more thing. The
app's grant on `dim_album` failed, and so did the Genie space: creating a space checks that its
tables exist, and none of the gold tables were in `album_club_gold` yet. Everything else went
through, including the pipeline's new configuration, so I ran the refresh job and then re-ran
the failed deploy, which created the space and its permissions.

The old gold tables were still in prod's `album_club` schema too, owned by the CI service
principal that deployed the pipeline. I dropped the ten of them with `DROP MATERIALIZED VIEW`,
the same as in dev.

With the *Rumours* override in, the club's favorite song came out as a tie. "Go Your Own Way"
and "Dreams" were each liked by all 7 people who rated it, with two top picks each. "Gold Dust
Woman" is down to five.

## What's left

That's the Genie space from the roadmap's list of extras. The other two are recommendations and
a look back at the series.
