//go:build integration

package repository

import (
	"context"
	"database/sql"
	"io/fs"
	"testing"
	"testing/fstest"
	"time"

	"github.com/Wei-Shaw/sub2api/migrations"
	"github.com/stretchr/testify/require"
	tcpostgres "github.com/testcontainers/testcontainers-go/modules/postgres"
)

func TestReleaseV0233UpgradePreservesV0229Data(t *testing.T) {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()
	pg, err := tcpostgres.Run(ctx, selectDockerImage(ctx, postgresImageTag),
		tcpostgres.WithDatabase("release_upgrade"), tcpostgres.WithUsername("postgres"),
		tcpostgres.WithPassword("postgres"), tcpostgres.BasicWaitStrategies())
	require.NoError(t, err)
	t.Cleanup(func() { _ = pg.Terminate(context.Background()) })
	dsn, err := pg.ConnectionString(ctx, "sslmode=disable&options=-c%20lock_timeout%3D5000")
	require.NoError(t, err)
	db, err := sql.Open("postgres", dsn)
	require.NoError(t, err)
	t.Cleanup(func() { _ = db.Close() })

	baseline := fstest.MapFS{}
	release := fstest.MapFS{}
	names, err := fs.Glob(migrations.FS, "*.sql")
	require.NoError(t, err)
	for _, name := range names {
		if name >= "282_" {
			continue
		}
		data, readErr := migrations.FS.ReadFile(name)
		require.NoError(t, readErr)
		release[name] = &fstest.MapFile{Data: data}
		if name < "280_" {
			baseline[name] = release[name]
		}
	}
	require.Len(t, baseline, 334)
	require.Len(t, release, 336)
	require.NoError(t, applyMigrationsFS(ctx, db, baseline))
	_, err = db.ExecContext(ctx, `
		INSERT INTO users (id, email, password_hash, balance) VALUES (1, 'upgrade@example.test', 'test-only', 123.45);
		INSERT INTO groups (id, name, platform, force_openai_fast) VALUES
		(100001, 'openai fast', 'openai', true), (100002, 'composite', 'composite', false);
		INSERT INTO payment_plans (id, name, group_id, duration_days, price)
		VALUES (1, 'legacy plan', 100001, 30, 100);
		INSERT INTO payment_orders (id, user_id, amount, pay_amount, bonus_amount, expires_at, out_trade_no, plan_id)
		VALUES (1, 1, 110, 100, 10, NOW() + INTERVAL '1 day', 'upgrade_0233', 1);
		INSERT INTO user_platform_quotas (user_id, platform, daily_limit_usd) VALUES (1, 'openai', 25);
	`)
	require.NoError(t, err)
	snapshot := func() string {
		var value string
		require.NoError(t, db.QueryRowContext(ctx, `SELECT jsonb_build_object(
			'users', (SELECT jsonb_agg(to_jsonb(u) ORDER BY id) FROM users u),
			'orders', (SELECT jsonb_agg(to_jsonb(o) ORDER BY id) FROM payment_orders o),
			'plans', (SELECT jsonb_agg(to_jsonb(p) ORDER BY id) FROM payment_plans p),
			'quotas', (SELECT jsonb_agg(to_jsonb(q) ORDER BY id) FROM user_platform_quotas q),
			'groups', (SELECT jsonb_agg(jsonb_build_object('id', id, 'force_openai_fast', force_openai_fast) ORDER BY id) FROM groups),
			'checksums', (SELECT jsonb_agg(to_jsonb(m) ORDER BY filename) FROM schema_migrations m WHERE filename < '280_')
		)::text`).Scan(&value))
		return value
	}
	_, err = db.ExecContext(ctx, `
 INSERT INTO accounts(id,name,platform,type) VALUES (1,'test','openai','apikey');
 INSERT INTO api_keys(id,user_id,key,name,group_id) VALUES (1,1,'only-for-test','test',100001);
 UPDATE groups SET image_price_4k = 0.15 WHERE id=100001;`)
	require.NoError(t, err)
	const usage = `INSERT INTO usage_logs(user_id, api_key_id, account_id, model, image_count, image_size, video_count, billing_mode)
 VALUES (1, 1, 1, 'test', 1, $1, $2, 'token')`
	_, err = db.ExecContext(ctx, usage, "4K", 0)
	require.NoError(t, err)
	_, err = db.ExecContext(ctx, usage, "8K", 0)
	require.ErrorContains(t, err, "usage_logs_image_billing_size_check")
	before := snapshot()
	require.NoError(t, applyMigrationsFS(ctx, db, release))
	require.NoError(t, applyMigrationsFS(ctx, db, release))
	require.JSONEq(t, before, snapshot())
	var applied int
	require.NoError(t, db.QueryRowContext(ctx, "SELECT COUNT(*) FROM schema_migrations").Scan(&applied))
	require.Equal(t, 336, applied)

	var valid bool
	require.NoError(t, db.QueryRowContext(ctx, `SELECT image_price_8k IS NULL AND image_price_4k = 0.15 FROM groups WHERE id=100001`).Scan(&valid))
	require.True(t, valid)
	for _, size := range []string{"1K", "2K", "4K", "8K", "mixed"} {
		_, err = db.ExecContext(ctx, usage, size, 0)
		require.NoError(t, err, size)
	}
	_, err = db.ExecContext(ctx, usage, nil, 1)
	require.NoError(t, err)
	_, err = db.ExecContext(ctx, usage, "invalid", 0)
	require.ErrorContains(t, err, "usage_logs_image_billing_size_check")
	_, err = db.ExecContext(ctx, `INSERT INTO content_moderation_logs(user_id,flagged,action,mode) VALUES
 (1,true,'openai_safety','cyber_log_only'),(1,true,'claude_safeguard','cyber_log_only'),(1,true,'cyber_policy','post_upstream')`)
	require.NoError(t, err)
	repo := NewContentModerationRepository(db)
	for exclude, want := range map[bool]int{true: 0, false: 1} {
		count, err := repo.CountFlaggedByUserSince(ctx, 1, time.Unix(0, 0), exclude)
		require.NoError(t, err)
		require.Equal(t, want, count)
		// The v0.2.29 predicate does not know the two new actions.
		var legacy int
		require.NoError(t, db.QueryRowContext(ctx, `SELECT count(*) FROM content_moderation_logs WHERE user_id=1 AND flagged
   AND action <> 'hash_block' AND mode NOT IN ('cyber_log_only','risk_control_log_only')
   AND ($1::bool IS FALSE OR action <> 'cyber_policy')`, exclude).Scan(&legacy))
		require.Equal(t, want, legacy)
	}
	require.NoError(t, applyMigrationsFS(ctx, db, baseline))
	_, err = db.ExecContext(ctx, usage, "4K", 0)
	require.NoError(t, err)
	require.JSONEq(t, before, snapshot())
}
