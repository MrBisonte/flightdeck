-- The footer of every page.

-- name: freshness
SELECT strftime(epoch_ms(last_srv), '%Y-%m-%dT%H:%M:%SZ') AS last_iso,
       strftime(epoch_ms(last_srv), '%-d %B %Y, %H:%M UTC') AS last_text
FROM warehouse_manifest
