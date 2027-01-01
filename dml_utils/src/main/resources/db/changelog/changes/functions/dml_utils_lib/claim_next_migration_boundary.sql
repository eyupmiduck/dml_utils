CREATE OR REPLACE FUNCTION dml_utils_lib.claim_next_migration_boundary(
    i_run_id dml_utils_data.non_null_bigint,
    i_partition_wise dml_utils_data.non_null_boolean,
    i_key_kinds dml_utils_data.non_null_element_text_array,
    i_default_schema_name dml_utils_data.non_null_text,
    i_default_table_name dml_utils_data.non_null_text,
    i_attempt_started_at dml_utils_data.non_null_timestamptz,
    OUT o_boundary_no bigint,
    OUT o_leaf_ordinal integer,
    OUT o_chunk_schema_name text,
    OUT o_chunk_table_name text,
    OUT o_start_values text[],
    OUT o_end_values text[],
    OUT o_is_final boolean,
    OUT o_claimed_at timestamptz,
    OUT o_has_more boolean
)
    RETURNS record
    LANGUAGE plpgsql
    VOLATILE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
AS
$$
DECLARE
    l_new_attempt boolean;
BEGIN
    -- Atomically claim the lowest pending chunk-start boundary. The join with
    -- the next boundary excludes the terminal high-water boundary, which has no
    -- following boundary. FOR NO KEY UPDATE locks only the claimed row b (not
    -- next, so adjacent claims do not skip each other) and is enough because a
    -- claimed boundary's key never changes; unlike FOR UPDATE it does not block
    -- the FOR KEY SHARE check a migration_error foreign-key insert takes
    -- (dml-aw7.18). SKIP LOCKED lets another worker take the next pending row
    -- immediately instead of waiting for this claim.
    --
    -- A boundary whose retry_after is in the future is skipped by workers during
    -- the global backoff; a boundary carrying retry state from a different
    -- processing attempt is immediately eligible and its stale retry state is
    -- reset below. A fresh boundary (NULL attempt timestamp, zero count, NULL
    -- retry_after) needs no reset or stamp, avoiding a per-chunk UPDATE on the
    -- normal success path.
    SELECT b.boundary_no,
           b.retry_attempt_started_at IS DISTINCT FROM i_attempt_started_at
               AND (b.retry_attempt_started_at IS NOT NULL
               OR b.retry_count::integer <> 0
               OR b.retry_after IS NOT NULL)
    INTO o_boundary_no, l_new_attempt
    FROM dml_utils_data.migration_boundary AS b
             JOIN dml_utils_data.migration_boundary AS next
                  ON next.run_id = b.run_id
                      AND next.boundary_no = b.boundary_no + 1
    WHERE b.run_id = i_run_id
      AND b.completed_at IS NULL
      AND b.cancelled_at IS NULL
      AND (b.retry_attempt_started_at IS DISTINCT FROM i_attempt_started_at
        OR b.retry_after IS NULL
        OR b.retry_after <= pg_catalog.clock_timestamp())
    ORDER BY b.boundary_no
    LIMIT 1 FOR NO KEY UPDATE OF b SKIP LOCKED;

    IF NOT FOUND THEN
        -- All outputs stay NULL when nothing is claimable: either the run is
        -- done or every remaining pending boundary is locked by another worker
        -- or waiting out a retry_after backoff.
        RETURN;
    END IF;

    -- Lazily reset the persisted retry budget only when a new processing attempt
    -- claims a boundary that still carries stale retry state. The row lock just
    -- acquired covers the update.
    IF l_new_attempt THEN
        UPDATE dml_utils_data.migration_boundary
        SET retry_attempt_started_at = i_attempt_started_at,
            retry_count              = 0,
            retry_after              = NULL
        WHERE run_id = i_run_id
          AND boundary_no = o_boundary_no;
    END IF;

    -- Derive the render inputs and o_has_more in one statement rather than
    -- calling migration_chunk_render_inputs and then running a second query. That
    -- removes two per-chunk SQL statements while keeping the public helper for
    -- explain/direct callers; keep this query and its partition-wise handling in
    -- step with migration_chunk_render_inputs. The claimed row b is locked, so
    -- the render-input lookup sees the same boundary and following boundary as the
    -- claim query. o_has_more uses the same join+next shape as the claim query so
    -- the terminal boundary is not mistaken for pending work; it may include
    -- boundaries currently claimed by other workers or waiting out a retry
    -- backoff, because the caller uses it only to decide whether to throttle
    -- after a successful chunk.
    DECLARE
        l_end_leaf_ordinal     integer;
        l_terminal_bigint      bigint[];
        l_terminal_text        text[];
        l_terminal_uuid        uuid[];
        l_terminal_timestamptz timestamptz[];
        l_terminal_bytea       bytea[];
        l_terminal_key         dml_utils_data.migration_key;
    BEGIN
        SELECT b.leaf_ordinal,
               next.leaf_ordinal,
               leaf.leaf_schema_name::text,
               leaf.leaf_name::text,
               (leaf.terminal_boundary_id).bigint_values,
               (leaf.terminal_boundary_id).text_values,
               (leaf.terminal_boundary_id).uuid_values,
               (leaf.terminal_boundary_id).timestamptz_values,
               (leaf.terminal_boundary_id).bytea_values,
               pair.o_start_values,
               pair.o_end_values,
               NOT EXISTS (SELECT 1
                           FROM dml_utils_data.migration_boundary AS later
                           WHERE later.run_id = b.run_id
                             AND later.boundary_no = b.boundary_no + 2),
               EXISTS (SELECT 1
                       FROM dml_utils_data.migration_boundary AS later
                                JOIN dml_utils_data.migration_boundary AS later_next
                                     ON later_next.run_id = later.run_id
                                         AND later_next.boundary_no = later.boundary_no + 1
                       WHERE later.run_id = b.run_id
                         AND later.boundary_no <> b.boundary_no
                         AND later.completed_at IS NULL
                         AND later.cancelled_at IS NULL)
        INTO o_leaf_ordinal, l_end_leaf_ordinal, o_chunk_schema_name,
            o_chunk_table_name, l_terminal_bigint, l_terminal_text,
            l_terminal_uuid, l_terminal_timestamptz, l_terminal_bytea,
            o_start_values, o_end_values, o_is_final, o_has_more
        FROM dml_utils_data.migration_boundary AS b
                 JOIN dml_utils_data.migration_boundary AS next
                      ON next.run_id = b.run_id
                          AND next.boundary_no = b.boundary_no + 1
                 LEFT JOIN dml_utils_data.migration_run_leaf AS leaf
                           ON leaf.run_id = b.run_id
                               AND leaf.leaf_ordinal = b.leaf_ordinal
                 CROSS JOIN LATERAL dml_utils_lib.migration_key_pair_values(
                i_start_key => b.boundary_id,
                i_end_key => next.boundary_id,
                i_key_kinds => i_key_kinds) AS pair
        WHERE b.run_id = i_run_id
          AND b.boundary_no = o_boundary_no;

        IF FOUND THEN
            IF i_partition_wise::boolean THEN
                IF o_chunk_schema_name IS NULL THEN
                    RAISE EXCEPTION 'partition tree changed for run %: leaf ordinal % is missing from the manifest',
                        i_run_id, o_leaf_ordinal
                        USING ERRCODE = '55000';
                END IF;

                -- The next boundary belongs to a different leaf, so this is the
                -- last chunk of this leaf and the next leaf's start is not a valid
                -- upper bound for it. End it at the leaf's calculation-time
                -- high-water snapshot and make the bound inclusive, so deletes
                -- since calculation cannot regress it.
                IF l_end_leaf_ordinal IS DISTINCT FROM o_leaf_ordinal THEN
                    l_terminal_key := ROW (l_terminal_bigint, l_terminal_text,
                        l_terminal_uuid,
                        l_terminal_timestamptz, l_terminal_bytea)::dml_utils_data.migration_key;
                    IF l_terminal_key IS NULL THEN
                        RAISE EXCEPTION 'leaf ordinal % of run % has no terminal snapshot',
                            o_leaf_ordinal, i_run_id
                            USING ERRCODE = '55000';
                    END IF;
                    o_end_values := dml_utils_lib.migration_key_values(
                            i_key => l_terminal_key,
                            i_key_kinds => i_key_kinds);
                    o_is_final := true;
                END IF;
            ELSE
                o_chunk_schema_name := i_default_schema_name;
                o_chunk_table_name := i_default_table_name;
            END IF;
        ELSE
            -- Preserve the helper's no-row output while still reporting has-more
            -- for the claimed boundary (only reachable if the following boundary
            -- disappears between the two reads).
            o_has_more := EXISTS (SELECT 1
                                  FROM dml_utils_data.migration_boundary AS later
                                           JOIN dml_utils_data.migration_boundary AS later_next
                                                ON later_next.run_id = later.run_id
                                                    AND later_next.boundary_no = later.boundary_no + 1
                                  WHERE later.run_id = i_run_id
                                    AND later.boundary_no <> o_boundary_no
                                    AND later.completed_at IS NULL
                                    AND later.cancelled_at IS NULL);
        END IF;
    END;

    o_claimed_at := pg_catalog.clock_timestamp();
END;
$$;

COMMENT ON FUNCTION dml_utils_lib.claim_next_migration_boundary IS
    'Atomically claims the lowest eligible pending chunk-start boundary for a run '
        'with FOR NO KEY UPDATE OF b SKIP LOCKED in boundary_no order and returns '
        'the start/end key values, leaf, chunk schema/table, final flag, claim '
        'timestamp (clock_timestamp() for complete_migration_boundary), and '
        'whether another pending chunk-start boundary remains (o_has_more, for '
        'worker throttling). The render-input derivation and has-more check are '
        'inlined from migration_chunk_render_inputs (which remains available for '
        'direct/explain callers) to avoid extra per-chunk statements. A boundary '
        'with retry_after in the future is skipped '
        'during the global backoff; a new i_attempt_started_at lazily resets the '
        'persisted retry_count/retry_attempt_started_at/retry_after state only when '
        'the claimed boundary still carries retry state (a fresh boundary needs no '
        'reset update). The row lock is held until the caller''s transaction ends, '
        'so the claim, chunk SQL and completion commit atomically and a failed '
        'chunk leaves the boundary pending. Returns all NULLs when nothing is '
        'claimable. SECURITY DEFINER with search_path = pg_catalog, pg_temp so '
        'the invoker-owned worker can lock the metadata row without write grants; '
        'returns 55000 for a missing manifest leaf or terminal snapshot.';
