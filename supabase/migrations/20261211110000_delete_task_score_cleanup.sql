-- Keep task deletion and score cleanup atomic so completed task deletes do not
-- leave daily_scores inflated with orphaned score_events.
CREATE OR REPLACE FUNCTION public.delete_task_and_recalculate_score(
  p_task_id uuid,
  p_user_id uuid DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := COALESCE(auth.uid(), p_user_id);
  v_deleted_count int;
  v_dates date[];
  v_date date;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Not authenticated';
  END IF;

  SELECT COALESCE(array_agg(DISTINCT se.date), ARRAY[]::date[])
  INTO v_dates
  FROM public.score_events se
  WHERE se.user_id = v_user_id
    AND se.reference_id = p_task_id
    AND se.event_type IN ('task_complete', 'recurring_bonus');

  DELETE FROM public.tasks t
  WHERE t.id = p_task_id
    AND t.user_id = v_user_id;

  GET DIAGNOSTICS v_deleted_count = ROW_COUNT;
  IF v_deleted_count = 0 THEN
    RETURN;
  END IF;

  DELETE FROM public.score_events se
  WHERE se.user_id = v_user_id
    AND se.reference_id = p_task_id
    AND se.event_type IN ('task_complete', 'recurring_bonus');

  FOREACH v_date IN ARRAY v_dates
  LOOP
    INSERT INTO public.daily_scores (
      user_id,
      date,
      task_points,
      habit_points,
      streak_bonus,
      total_score,
      tasks_completed,
      habits_completed
    )
    SELECT
      v_user_id,
      v_date,
      COALESCE(SUM(se.points) FILTER (
        WHERE se.event_type IN ('task_complete', 'recurring_bonus')
      ), 0)::int,
      COALESCE(SUM(se.points) FILTER (
        WHERE se.event_type = 'habit_complete'
      ), 0)::int,
      COALESCE(SUM(se.points) FILTER (
        WHERE se.event_type = 'streak_bonus'
      ), 0)::int,
      COALESCE(SUM(se.points), 0)::int,
      COALESCE(COUNT(*) FILTER (
        WHERE se.event_type IN ('task_complete', 'recurring_bonus')
      ), 0)::int,
      COALESCE(COUNT(*) FILTER (
        WHERE se.event_type = 'habit_complete'
      ), 0)::int
    FROM public.score_events se
    WHERE se.user_id = v_user_id
      AND se.date = v_date
    ON CONFLICT (user_id, date) DO UPDATE
    SET task_points = EXCLUDED.task_points,
        habit_points = EXCLUDED.habit_points,
        streak_bonus = EXCLUDED.streak_bonus,
        total_score = EXCLUDED.total_score,
        tasks_completed = EXCLUDED.tasks_completed,
        habits_completed = EXCLUDED.habits_completed;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION public.delete_task_and_recalculate_score(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_task_and_recalculate_score(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_task_and_recalculate_score(uuid, uuid) TO service_role;
