# Album Club on Databricks, Part 9: Running It Every Week

The club meets on Sundays, and since part 7 the ratings go into an app instead of OneNote. On Free
Edition an app stops 24 hours after it starts, so before each meeting I had to remember to open
the workspace and start it. Now a job starts it on Sunday morning and another one stops it that
night.

That leaves one manual step from part 8. When a save can't start the refresh, the app tells you
the rating will be on the dashboard after the next refresh, but nothing made sure there'd be a
next one. Now the refresh also runs every Monday morning.

The code for this post is tagged `post-09` in
[CraftingBytes/album-club-databricks](https://github.com/CraftingBytes/album-club-databricks).

## A job that starts the app

A job task can run a Python file, and the Databricks SDK can start and stop an app, so the whole
thing is a short script, `src/app_power.py`:

```python
def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["start", "stop"])
    parser.add_argument("--app", required=True)
    args = parser.parse_args()
    apps = WorkspaceClient().apps  # as the job's run-as identity
    state = apps.get(args.app).compute_status.state
    # Someone may have started it by hand already, or it may have stopped on its own.
    if args.action == "start" and state != ComputeState.ACTIVE:
        apps.start_and_wait(args.app)
    elif args.action == "stop" and state != ComputeState.STOPPED:
        apps.stop_and_wait(args.app)
    print(f"{args.app}: {apps.get(args.app).compute_status.state.value}")
```

`WorkspaceClient()` with no arguments picks up the job's own credentials, so there's no token to
store. In prod the jobs run as the CI service principal (the bundle's `run_as` from part 2), and
the prod target gives that service principal `CAN_MANAGE` on everything it deploys, the app
included. In dev they run as me, and I own my dev app.

The script itself is a few calls on `apps`. `apps.get` returns the app, and its `compute_status.state` says
whether it's `ACTIVE`, `STOPPED` or on its way between the two. `start_and_wait` and
`stop_and_wait` start or stop it and don't return until it gets there, so the job's run doesn't
finish while the app is still coming up.

The two jobs live in their own file, `resources/album_club_app_power.yml`. They're the same job
twice with a different schedule and argument:

```yaml
album_club_app_start:
  name: album_club_app_start
  schedule:
    quartz_cron_expression: "0 0 8 ? * SUN"
    timezone_id: America/Los_Angeles
  tasks:
    - task_key: start_app
      spark_python_task:
        python_file: ../src/app_power.py
        parameters: [start, "--app=${resources.apps.ratings_app.name}"]
      environment_key: serverless
```

The stop job is the same at `0 0 20 ? * SUN`, 8 PM. Quartz cron has a seconds field first, so
`0 0 8 ? * SUN` is 8:00:00 AM on Sundays, and the `?` says "no particular day of the month", since
the day of the week is set. The task's `parameters` become the script's command-line arguments,
which is what `argparse` reads. The app name comes from `${resources.apps.ratings_app.name}`, so the
dev jobs start the dev app and the prod jobs start the prod one.

Members can still change their own ratings from part 8, but only while the app is up, which is
now Sundays from 8 to 8.

## What starting an app brings back

Starting a stopped app creates a new deployment from the bundle's source folder in the
workspace, the same folder `databricks bundle deploy` uploads to, so it runs the latest code. When I deployed this post's
code to dev, the app was stopped, and the deploy didn't create a deployment. When the start job
ran a few minutes later, the app got a new one, built from the files that deploy had just
uploaded. So if CI deploys new app code to prod midweek while the app is stopped, the Sunday
start picks it up.

Both apps were stopped when I got to this, with this message:

```text
App compute was stopped due to workspace or account status.
```

The day before, the workspace had hit Free Edition's daily compute limit, and that stopped the
apps along with everything else. This is the "it may have stopped on its own" case in the script's
comment. The start job doesn't care how the app stopped, so next Sunday it comes back either way.

## The refresh runs on Mondays

Every save in the app starts `album_club_refresh`, so most weeks the dashboard is up to date a
few minutes after the meeting. But a save doesn't always get its refresh. In part 8 the first
prod save hit a permission error, and on a day when the workspace is over its compute limit, the
refresh can't run at all. Either way the change record is safe in the volume, and the app says:

```text
Saved W155, but the refresh didn't start. It will be on the dashboard after the next one.
```

The schedule makes sure there is a next one:

```yaml
album_club_refresh:
  name: album_club_refresh
  # Each save in the app starts this job. The weekly run picks up any save whose refresh
  # didn't start, the morning after the meeting, when the free daily compute limit has reset.
  schedule:
    quartz_cron_expression: "0 0 6 ? * MON"
    timezone_id: America/Los_Angeles
```

I put it on Monday morning instead of right after the app stops on Sunday night. If Sunday is
the day the compute limit runs out, a run at 8:30 that night would fail too, and Monday is a new
day either way. The refresh reads every change record in the volume, so it doesn't matter how many
saves missed their refresh or when they happened.

Nothing in the chain needs OneNote anymore, so there's nothing else to schedule. The meeting goes
into the app, the app's save starts the refresh, and the Monday run catches whatever that missed.

## Finding out when it fails

With the schedules in place, nobody is watching when these jobs run. If the start job fails at 8
AM, the first sign would be someone at the meeting saying the app won't load. A job can send an
email when a run fails, so each of the three jobs gets:

```yaml
      email_notifications:
        on_failure: ["${var.admin_user}"]
```

`admin_user` is the variable from part 6 that the schema grant goes to, so the emails come to
me. If a Sunday start fails, I can start the app by hand before the meeting, and if the Monday
refresh fails, I know the dashboard is behind.

## Schedules in dev

The dev target uses `mode: development`, and development mode deploys every schedule paused. After
`databricks bundle deploy`, all three dev jobs show their schedules with `pause_status: PAUSED`,
so my dev app doesn't start itself every Sunday and the dev refresh doesn't run every Monday. In
prod they're live.

To try the jobs in dev, I ran each one by hand:

```bash
databricks bundle run album_club_app_start
databricks bundle run album_club_app_stop
```

## Trying it

In dev, the start job took about two and a half minutes. The app came up with a fresh deployment
and was running by the time I checked again. The stop job took about a minute, and the app went
back to `STOPPED`.

To check the email, I ran the dev start job once with an app name that doesn't exist.
`python_params` replaces the job's parameters for that one run:

```bash
databricks jobs run-now --json '{"job_id": <job id>, "python_params": ["start", "--app=no-such-app"]}'
```

The run failed, and I got the email.

## Prod

Pushing to `main` ran the checks and the deploy:

```text
Updated jobs.album_club_refresh
Created jobs.album_club_app_stop
Created jobs.album_club_app_start
Created jobs.album_club_app_stop.permissions
Created jobs.album_club_app_start.permissions
Files: 64 uploaded, 0 deleted
Resources: 4 created, 1 changed, 0 deleted, 15 unchanged
```

The refresh job counts as changed because of its new schedule. In prod all three schedules show
`pause_status: UNPAUSED`, and the jobs run as the CI service principal.

The push went out on a Sunday, and the app was up for the meeting that afternoon. We played The
Who's *Quadrophenia*, week 162. A rating change for the week before went in at 3:38 PM and the
meeting at 3:39, and each save started a refresh. The job only runs one at a time, so the second
refresh waited for the first, and the dashboard had the new meeting by 4:05. At 8 PM the stop job
ran for 17 seconds and the app was `STOPPED` again.

On Monday at 6 AM the refresh ran on its schedule and took about 13 minutes. Every save from
Sunday had already started its own refresh, so this week it had nothing to catch up on.

## Next: a Genie space

That's the last of the posts on the roadmap, and the club's data now takes care of itself from week
to week. In part 10 I set up a Genie space on the gold tables, so any of us can ask questions like
"who rates 70s prog highest?" in plain English.
