ALTER TABLE public.profiles ALTER COLUMN sparks SET DEFAULT 5000;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS daily_streak integer NOT NULL DEFAULT 0;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS referred_by uuid;

CREATE OR REPLACE FUNCTION public.claim_daily()
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE _uid uuid := auth.uid(); _last timestamptz; _streak int; _bal integer;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth required'; END IF;
  SELECT last_daily_at, daily_streak INTO _last, _streak FROM profiles WHERE id = _uid;
  IF _last IS NOT NULL AND _last > now() - interval '20 hours' THEN
    RAISE EXCEPTION 'daily already claimed';
  END IF;
  IF _last IS NOT NULL AND _last > now() - interval '48 hours' THEN _streak := COALESCE(_streak,0) + 1; ELSE _streak := 1; END IF;
  UPDATE profiles SET last_daily_at = now(), daily_streak = _streak WHERE id = _uid;
  _bal := public._sparks_adjust(_uid, 50 * LEAST(_streak, 7), 'daily', jsonb_build_object('streak', _streak));
  RETURN _bal;
END $$;

CREATE OR REPLACE FUNCTION public.claim_referral(_username text)
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE _uid uuid := auth.uid(); _ref uuid; _me profiles%ROWTYPE;
BEGIN
  IF _uid IS NULL THEN RAISE EXCEPTION 'auth required'; END IF;
  SELECT * INTO _me FROM profiles WHERE id = _uid;
  IF _me.referred_by IS NOT NULL THEN RAISE EXCEPTION 'invite already used'; END IF;
  IF _me.created_at < now() - interval '3 days' THEN RAISE EXCEPTION 'invites are for new accounts only'; END IF;
  SELECT id INTO _ref FROM profiles WHERE lower(username) = lower(_username);
  IF _ref IS NULL OR _ref = _uid THEN RAISE EXCEPTION 'invalid invite'; END IF;
  UPDATE profiles SET referred_by = _ref WHERE id = _uid;
  PERFORM public._sparks_adjust(_ref, 500, 'invite_reward', jsonb_build_object('user', _uid));
  RETURN public._sparks_adjust(_uid, 500, 'invite_reward', jsonb_build_object('by', _ref));
END $$;
REVOKE EXECUTE ON FUNCTION public.claim_referral(text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.claim_referral(text) TO authenticated;

CREATE OR REPLACE FUNCTION public.feed_for_you(_limit integer DEFAULT 8, _exclude uuid[] DEFAULT '{}', _seed text DEFAULT '')
RETURNS TABLE(id uuid, author_id uuid, video_url text, caption text, view_count integer, created_at timestamptz, username text, display_name text, avatar_url text, like_count integer, comment_count integer, share_count integer, liked_by_me boolean, subscribed boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  WITH me AS (SELECT auth.uid() AS uid),
  base AS (
    SELECT p.id, p.author_id, p.video_url, p.caption, p.view_count, p.created_at,
           pr.username, pr.display_name, pr.avatar_url,
           COALESCE(tm.feed_bonus, 0) AS fb,
           (SELECT count(*) FROM likes l WHERE l.post_id = p.id)::int AS like_count,
           (SELECT count(*) FROM comments c WHERE c.post_id = p.id)::int AS comment_count,
           (SELECT count(*) FROM post_shares s WHERE s.post_id = p.id)::int AS share_count,
           EXISTS(SELECT 1 FROM likes l WHERE l.post_id = p.id AND l.user_id = (SELECT uid FROM me)) AS liked_by_me,
           EXISTS(SELECT 1 FROM subscriptions su WHERE su.subscriber_id = (SELECT uid FROM me) AND su.subscribed_to_id = p.author_id) AS subscribed,
           EXISTS(SELECT 1 FROM post_views v WHERE v.post_id = p.id AND v.user_id = (SELECT uid FROM me)) AS seen,
           (p.video_url LIKE 'yt:%') AS is_bot,
           EXTRACT(epoch FROM (now() - p.created_at)) / 86400.0 AS age_days
    FROM posts p
    LEFT JOIN profiles pr ON pr.id = p.author_id
    LEFT JOIN themes tm ON tm.key = pr.active_theme
    WHERE NOT (p.id = ANY(COALESCE(_exclude, '{}')))
  ),
  scored AS (
    SELECT b.*,
      CASE WHEN b.is_bot THEN 'bot' WHEN b.age_days <= 3 THEN 'fresh3' WHEN b.age_days <= 7 THEN 'fresh7' ELSE 'popular' END AS tier,
      ((ln(1 + b.view_count) + b.like_count * 3.0 + b.share_count * 6.0 + b.comment_count * 2.0
        + (CASE WHEN b.view_count > 0 THEN LEAST(1.0, (b.like_count + b.share_count)::numeric / b.view_count) * 8.0 ELSE 0 END) + 1.0)
       * (CASE WHEN b.subscribed THEN 2.5 ELSE 1.0 END) * (1.0 + b.fb)
       * (CASE WHEN b.view_count < 5 THEN 1.35 ELSE 1.0 END)
       * (1.0 + 6.0 / (6.0 + b.age_days * 24.0))
       * (0.55 + 0.9 * (abs(hashtext(b.id::text || _seed)) % 1000) / 1000.0))::numeric AS score
    FROM base b
  ),
  ranked AS (
    SELECT s.*, row_number() OVER (PARTITION BY s.seen, s.tier ORDER BY s.score DESC) AS rn FROM scored s
  )
  SELECT r.id, r.author_id, r.video_url, r.caption, r.view_count, r.created_at, r.username, r.display_name, r.avatar_url,
         r.like_count, r.comment_count, r.share_count, r.liked_by_me, r.subscribed
  FROM ranked r
  ORDER BY r.seen ASC,
    r.rn::numeric / CASE r.tier WHEN 'popular' THEN 0.5 WHEN 'fresh3' THEN 0.3 WHEN 'fresh7' THEN 0.2 ELSE 0.08 END ASC,
    r.score DESC
  LIMIT GREATEST(1, LEAST(_limit, 30));
$$;
REVOKE EXECUTE ON FUNCTION public.feed_for_you(integer, uuid[], text) FROM public, anon;
GRANT EXECUTE ON FUNCTION public.feed_for_you(integer, uuid[], text) TO authenticated;