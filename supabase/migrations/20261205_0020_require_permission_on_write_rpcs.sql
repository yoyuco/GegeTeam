-- Chặn tài khoản thường (kể cả Trial) gọi các hàm SECURITY DEFINER ghi dữ liệu
-- mà không kiểm tra người gọi. Nối tiếp migration 20261205_0010 (hàm
-- require_permission, đã vá 3 hàm vai trò) và mục "CÒN TỒN" của 20260919_0030.
--
-- PHẠM VI (đo 05/12/2026 trên prod):
--   37 hàm loại B: frontend gọi, thêm require_permission(<mã quyền>) ở dòng đầu thân hàm.
--   51 hàm loại C: frontend không gọi (chỉ cron, trigger, hàm khác gọi, hoặc hàm hỏng),
--                  thu hồi EXECUTE khỏi PUBLIC, anon, authenticated.
--   3 hàm currency v1 kiểm tra bằng mã quyền sai (vốn chặn mọi người): thu hồi ở mục 5.
--   Loại A (get_current_profile_id) giữ nguyên.
--
-- CÁCH SỬA:
--   0. Kiểm tra md5 thân hàm của 37 hàm loại B. Nếu hàm nào đã bị sửa trên prod
--      sau lần soát này thì dừng cả migration, để không ghi đè bản mới bằng bản cũ.
--   1. Thêm require_permission(code, context). Quyền trong app gán theo game và theo
--      lĩnh vực (CURRENCY, SERVICE). require_permission(code) gọi has_permission với
--      ngữ cảnh rỗng nên chỉ người được gán TOÀN CỤC mới qua. Đo 05/12/2026 có
--      nhân viên chỉ được gán theo lĩnh vực hay theo game (trader1/CURRENCY,
--      trader2@POE_1, POE_2, DIABLO_4, farmer@DIABLO_4/SERVICE), nên hàm tiền tệ và
--      hàm boosting phải truyền ngữ cảnh (game của đơn + lĩnh vực) để không chặn nhầm.
--   2. 28 hàm loại B ngắn: chép nguyên thân hàm từ pg_get_functiondef, chỉ thêm một
--      dòng PERFORM. Ký tự xuống dòng \r\n trên prod được đổi thành \n và khoảng
--      trắng cuối dòng bị bỏ, nội dung khác giữ nguyên. Đã so ngày 05/12/2026: bỏ
--      dòng PERFORM ra thì md5 của cả 28 thân hàm trong file khớp md5 của prosrc
--      trên prod (sau khi đổi \r\n và bỏ khoảng trắng cuối dòng).
--   3. 9 hàm loại B dài (6–10 nghìn ký tự mỗi hàm) KHÔNG chép nguyên vào file này
--      để tránh chép sai. Khối DO ở mục 3 đọc pg_get_functiondef ngay lúc chạy,
--      chèn dòng PERFORM sau chữ BEGIN đầu tiên của thân hàm rồi EXECUTE. Khối này
--      tự kiểm tra kết quả chỉ khác bản gốc đúng một dòng chèn. Thử bằng SELECT
--      ngày 05/12/2026 thì cả 9 hàm chèn đúng chỗ.
--   4. Loại C: REVOKE. Hàm gọi lồng từ hàm SECURITY DEFINER khác (chủ là postgres)
--      vẫn chạy vì quyền được xét theo chủ hàm ngoài. Hai cron job chạy bằng postgres.
--      Đã kiểm tra: không hàm SECURITY INVOKER, view hay policy RLS nào gọi các hàm này.
--
-- CREATE OR REPLACE giữ nguyên ACL cũ. Hàm có khối EXCEPTION WHEN OTHERS sẽ bắt lỗi
-- 42501 và trả về success=false kèm câu "Bạn không có quyền ...", ghi vẫn bị chặn.
--
-- CHƯA SỬA: nhiều hàm loại B vẫn lấy người thao tác từ tham số do client gửi
-- (p_user_id, p_completed_by, p_completed_by_id, p_current_user_id), nên cột
-- created_by, updated_by, delivered_by vẫn giả được. Sửa việc này đổi hành vi nên
-- để migration sau.

BEGIN;

-- 0. Dừng nếu thân hàm trên prod đã khác bản đã soát --------------------------------

DO $chk$
DECLARE
    r record;
    v_bad text := '';
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            ('public.cancel_purchase_order(uuid,uuid)', '905e3e255e3fcbb845d10c7bb8b80dfb'),
            ('public.complete_purchase_order_wac(uuid,uuid,text[],uuid)', 'f087aef15ed5a5c96e45e7837eb50472'),
            ('public.complete_sale_order_v2(uuid,uuid)', 'c6c54216f062945eef7704e7808adcd4'),
            ('public.create_business_process_direct(text,text,text,boolean,uuid,uuid,text,uuid,text)', '4e4803bbbe4a152e0e3892021fe8dede'),
            ('public.create_channel_direct(text,text,text,text,text,boolean,uuid)', '3eff1f5389696cb5d451fd46a3cab477'),
            ('public.create_fee_direct(text,text,text,text,numeric,text,boolean,uuid)', '4419513aa13cb27b010a46d069178cb1'),
            ('public.create_game_account_direct(text,text,text,text,boolean)', '9995db9b9913f5cfe479f3d208da91b7'),
            ('public.create_shift_assignment_direct(uuid,uuid,uuid,uuid,text,boolean)', '41fcd89acd82a8c5bb4fd251b35d5b37'),
            ('public.create_work_shift_direct(text,time without time zone,time without time zone,text,boolean)', '96ba476a2811e6cec202c7aa25208628'),
            ('public.delete_business_process_direct(uuid)', '6c69d17641e6732007833dcc84fdba50'),
            ('public.delete_channel_direct(uuid)', '4c01155770283378a435eda7c56ded92'),
            ('public.delete_fee_direct(uuid)', 'f41ba7a0603c46043f9c1e87d831d228'),
            ('public.delete_game_account_direct(uuid)', 'e4c7c38f077df33cf123016f6b0e7baa'),
            ('public.delete_process_fee_mappings_direct(uuid)', '16bf31e1aa701ba2609d001da0257367'),
            ('public.delete_shift_assignment_direct(uuid)', '17a0d60688939a05df84f8c26feaba83'),
            ('public.delete_work_shift_direct(uuid)', '8ec3361ca56bd42626a07b7e979a4f95'),
            ('public.insert_process_fee_mappings_direct(uuid,uuid[])', 'bcc03824cd5a66bee9d0896899e18775'),
            ('public.toggle_customer_playing(uuid,boolean,uuid)', '452cb88deb3dcc002007608049bd8354'),
            ('public.update_business_process_direct(uuid,text,text,text,boolean,uuid,text,uuid,text)', '0f16fc4e290648e48377d103359e9fed'),
            ('public.update_channel_direct(uuid,text,text,text,text,text,boolean,uuid)', 'd805900e3e07c404933e4f0b56e300ca'),
            ('public.update_currency_order_proofs(uuid,jsonb)', 'd8cd1646c53c5ece0f83ba82b1f2190f'),
            ('public.update_fee_direct(uuid,text,text,text,text,numeric,text,boolean)', 'b7f5e5c5c3514d657399c7d295e0aea6'),
            ('public.update_game_account_direct(uuid,text,text,text,text,boolean)', 'b87b6ee161b22fba5982aca0f4b6c9b5'),
            ('public.update_order_line_machine_info_v1(uuid,text)', '096613041c06c21d8534c12c44ba0c4f'),
            ('public.update_party_info(uuid,text,jsonb,text,uuid)', 'e06515cd29add3fea8675029f6908bb8'),
            ('public.update_profile_status_direct(uuid,text,text)', '03c4b6b1e0b681eaf27e9232b94aa020'),
            ('public.update_shift_assignment_direct(uuid,uuid,uuid,uuid,uuid,text,boolean)', '882f42f7d8a3f7736b6d30906ed35f41'),
            ('public.update_work_shift_direct(uuid,text,time without time zone,time without time zone,text,boolean)', 'bd0c9b0994e82b431a14b92b2b61c3d2'),
            -- 9 hàm dài ở mục 3
            ('public.assign_purchase_order(uuid)', '1964508c93004839f13954a646e90606'),
            ('public.assign_sell_order_with_inventory_v2(uuid,uuid,text)', '7f07fb8a4b1c885135c3addfcc82dc7e'),
            ('public.cancel_sell_order_with_inventory_rollback(uuid,uuid)', '8853e47c83f010d3b382ea9f1ffe9b71'),
            ('public.complete_exchange_currency_order(uuid,uuid,jsonb)', 'cc213d6eca865e560b1284e52634e70a'),
            ('public.confirm_purchase_order_receiving_v2(uuid,uuid,jsonb)', 'ea3e0c767dbe1670bab0067fe0049e36'),
            ('public.create_currency_purchase_order_draft(uuid,numeric,numeric,text,text,text,uuid,text,text,text,text,integer,uuid)', '415f8682c8111e4c5f3b92a52ac8da02'),
            ('public.create_currency_sell_order_draft(uuid,numeric,text,text,uuid,uuid,text,text,text,text,jsonb,uuid,text,timestamp with time zone,text,numeric,text)', '43b8b15c14b3ebf4ecac026161021183'),
            ('public.create_exchange_currency_order(uuid,uuid,uuid,numeric,uuid,numeric,text)', '44bf72ab55cc1c57527499a7b0328f8a'),
            ('public.process_sell_order_delivery(uuid,jsonb,uuid)', '3dcce6e6eae5d79b72b994a5c5288f16')
        ) AS t(sig, expected_md5)
    LOOP
        IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM r.expected_md5 THEN
            v_bad := v_bad || r.sig || ' ';
        END IF;
    END LOOP;

    IF v_bad <> '' THEN
        RAISE EXCEPTION 'Thân hàm đã đổi so với bản đã soát ngày 05/12/2026, soát lại trước khi chạy: %', v_bad;
    END IF;
END;
$chk$;

-- 1. require_permission có ngữ cảnh game và lĩnh vực ----------------------------------

CREATE OR REPLACE FUNCTION public.require_permission(p_permission_code text, p_context jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_jwt_role text := nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role';
BEGIN
    -- Giống require_permission(text): không có JWT (cron, SQL editor) và service_role được qua.
    IF v_jwt_role IS NULL OR v_jwt_role = 'service_role' THEN
        RETURN;
    END IF;

    -- p_context dạng {"game_code": "...", "business_area_code": "CURRENCY" | "SERVICE"}.
    -- Gán toàn cục luôn qua. Gán theo game hay lĩnh vực chỉ qua khi khớp ngữ cảnh.
    IF v_jwt_role <> 'authenticated'
       OR auth.uid() IS NULL
       OR NOT public.has_permission(p_permission_code, coalesce(p_context, '{}'::jsonb)) THEN
        RAISE EXCEPTION 'Bạn không có quyền thực hiện thao tác này (cần quyền %)', p_permission_code
            USING ERRCODE = '42501';
    END IF;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.require_permission(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.require_permission(text, jsonb) TO authenticated, service_role;

-- 2a. Trang Quản lý (src/pages/Manager.vue): admin:manage_roles -----------------------
-- Trang này chỉ mở khi auth.hasPermission('admin:manage_roles') (các mã khác trong
-- điều kiện canManage không có trong bảng permissions). Đo 05/12/2026: quyền thuộc
-- vai admin và mod, gán toàn cục cho 4 người đang active.

CREATE OR REPLACE FUNCTION public.create_business_process_direct(p_code text, p_name text, p_description text DEFAULT NULL::text, p_is_active boolean DEFAULT true, p_created_by uuid DEFAULT NULL::uuid, p_sale_channel_id uuid DEFAULT NULL::uuid, p_sale_currency text DEFAULT NULL::text, p_purchase_channel_id uuid DEFAULT NULL::uuid, p_purchase_currency text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_process_id UUID;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new process
  v_process_id := gen_random_uuid();

  -- Insert new business process (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO business_processes (
    id,
    code,
    name,
    description,
    is_active,
    created_at,
    created_by,
    sale_channel_id,
    sale_currency,
    purchase_channel_id,
    purchase_currency
  ) VALUES (
    v_process_id,
    p_code,
    p_name,
    p_description,
    p_is_active,
    NOW(),
    p_created_by,
    p_sale_channel_id,
    p_sale_currency,
    p_purchase_channel_id,
    p_purchase_currency
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo quy trình kinh doanh thành công',
    'process_id', v_process_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo quy trình kinh doanh: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_business_process_direct(p_process_id uuid, p_code text, p_name text, p_description text DEFAULT NULL::text, p_is_active boolean DEFAULT true, p_sale_channel_id uuid DEFAULT NULL::uuid, p_sale_currency text DEFAULT NULL::text, p_purchase_channel_id uuid DEFAULT NULL::uuid, p_purchase_currency text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_process_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if process exists
  SELECT EXISTS(SELECT 1 FROM business_processes WHERE id = p_process_id) INTO v_process_exists;

  IF NOT v_process_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy quy trình kinh doanh'
    );
  END IF;

  -- Update business process (this bypasses RLS due to SECURITY DEFINER)
  UPDATE business_processes
  SET
    code = p_code,
    name = p_name,
    description = p_description,
    is_active = p_is_active,
    created_at = NOW(),
    sale_channel_id = p_sale_channel_id,
    sale_currency = p_sale_currency,
    purchase_channel_id = p_purchase_channel_id,
    purchase_currency = p_purchase_currency
  WHERE id = p_process_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật quy trình kinh doanh thành công',
    'process_id', p_process_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật quy trình kinh doanh: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_business_process_direct(p_process_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_process_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if process exists
  SELECT EXISTS(SELECT 1 FROM business_processes WHERE id = p_process_id) INTO v_process_exists;

  IF NOT v_process_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy quy trình kinh doanh'
    );
  END IF;

  -- Delete business process (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM business_processes WHERE id = p_process_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa quy trình kinh doanh thành công',
    'process_id', p_process_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa quy trình kinh doanh: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_channel_direct(p_code text, p_name text, p_description text DEFAULT NULL::text, p_website_url text DEFAULT NULL::text, p_direction text DEFAULT 'BOTH'::text, p_is_active boolean DEFAULT true, p_created_by uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_channel_id UUID;
  v_channel_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new channel
  v_channel_id := gen_random_uuid();
  v_channel_name := COALESCE(p_name, 'Unnamed Channel');

  -- Insert new channel (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO channels (
    id,
    code,
    name,
    description,
    website_url,
    direction,
    is_active,
    created_by,
    created_at,
    updated_at
  ) VALUES (
    v_channel_id,
    p_code,
    v_channel_name,
    p_description,
    p_website_url,
    p_direction,
    p_is_active,
    p_created_by,
    NOW(),
    NOW()
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo kênh giao dịch thành công',
    'channel_id', v_channel_id,
    'channel_name', v_channel_name,
    'channel_code', p_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo kênh giao dịch: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_channel_direct(p_channel_id uuid, p_code text, p_name text, p_description text DEFAULT NULL::text, p_website_url text DEFAULT NULL::text, p_direction text DEFAULT 'BOTH'::text, p_is_active boolean DEFAULT true, p_updated_by uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_channel_exists BOOLEAN;
  v_channel_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if channel exists
  SELECT EXISTS(SELECT 1 FROM channels WHERE id = p_channel_id) INTO v_channel_exists;

  IF NOT v_channel_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy kênh giao dịch'
    );
  END IF;

  -- Get current channel name for response
  SELECT name INTO v_channel_name FROM channels WHERE id = p_channel_id;

  -- Update channel (this bypasses RLS due to SECURITY DEFINER)
  UPDATE channels
  SET
    code = p_code,
    name = p_name,
    description = p_description,
    website_url = p_website_url,
    direction = p_direction,
    is_active = p_is_active,
    updated_by = p_updated_by,
    updated_at = NOW()
  WHERE id = p_channel_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật kênh giao dịch thành công',
    'channel_id', p_channel_id,
    'channel_name', v_channel_name,
    'channel_code', p_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật kênh giao dịch: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_channel_direct(p_channel_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_channel_exists BOOLEAN;
  v_channel_name TEXT;
  v_channel_code TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if channel exists
  SELECT EXISTS(SELECT 1 FROM channels WHERE id = p_channel_id) INTO v_channel_exists;

  IF NOT v_channel_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy kênh giao dịch'
    );
  END IF;

  -- Get channel info for response
  SELECT name, code INTO v_channel_name, v_channel_code
  FROM channels WHERE id = p_channel_id;

  -- Delete channel (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM channels WHERE id = p_channel_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa kênh giao dịch thành công',
    'channel_id', p_channel_id,
    'channel_name', v_channel_name,
    'channel_code', v_channel_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa kênh giao dịch: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_fee_direct(p_code text, p_name text, p_direction text, p_fee_type text, p_amount numeric, p_currency text, p_is_active boolean DEFAULT true, p_created_by uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fee_id UUID;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new fee
  v_fee_id := gen_random_uuid();

  -- Insert new fee (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO fees (
    id,
    code,
    name,
    direction,
    fee_type,
    amount,
    currency,
    is_active,
    created_at,
    created_by
  ) VALUES (
    v_fee_id,
    p_code,
    p_name,
    p_direction,
    p_fee_type,
    p_amount,
    p_currency,
    p_is_active,
    NOW(),
    p_created_by
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo phí thành công',
    'fee_id', v_fee_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo phí: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_fee_direct(p_fee_id uuid, p_code text, p_name text, p_direction text, p_fee_type text, p_amount numeric, p_currency text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fee_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if fee exists
  SELECT EXISTS(SELECT 1 FROM fees WHERE id = p_fee_id) INTO v_fee_exists;

  IF NOT v_fee_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy phí'
    );
  END IF;

  -- Update fee (this bypasses RLS due to SECURITY DEFINER)
  UPDATE fees
  SET
    code = p_code,
    name = p_name,
    direction = p_direction,
    fee_type = p_fee_type,
    amount = p_amount,
    currency = p_currency,
    is_active = p_is_active,
    created_at = NOW()
  WHERE id = p_fee_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật phí thành công',
    'fee_id', p_fee_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật phí: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_fee_direct(p_fee_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_fee_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if fee exists
  SELECT EXISTS(SELECT 1 FROM fees WHERE id = p_fee_id) INTO v_fee_exists;

  IF NOT v_fee_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy phí'
    );
  END IF;

  -- Delete fee (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM fees WHERE id = p_fee_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa phí thành công',
    'fee_id', p_fee_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa phí: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.insert_process_fee_mappings_direct(p_process_id uuid, p_fee_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_count INTEGER;
  v_fee_id UUID;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  v_count := 0;

  -- Insert each fee mapping
  FOREACH v_fee_id IN ARRAY p_fee_ids
  LOOP
    INSERT INTO process_fees_map (process_id, fee_id)
    VALUES (p_process_id, v_fee_id);
    v_count := v_count + 1;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Thêm ' || v_count || ' mapping phí thành công',
    'inserted_count', v_count
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi thêm mapping phí: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_process_fee_mappings_direct(p_process_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_count INTEGER;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Count and delete existing mappings
  SELECT COUNT(*) INTO v_count
  FROM process_fees_map
  WHERE process_id = p_process_id;

  DELETE FROM process_fees_map
  WHERE process_id = p_process_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa ' || v_count || ' mapping phí thành công',
    'deleted_count', v_count
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa mapping phí: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_game_account_direct(p_game_code text, p_account_name text, p_purpose text DEFAULT 'INVENTORY'::text, p_server_attribute_code text DEFAULT NULL::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id UUID;
  v_account_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new account
  v_account_id := gen_random_uuid();
  v_account_name := COALESCE(p_account_name, 'Unnamed Account');

  -- Insert new game account (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO game_accounts (
    id,
    game_code,
    account_name,
    purpose,
    server_attribute_code,
    is_active,
    created_at,
    updated_at
  ) VALUES (
    v_account_id,
    p_game_code,
    v_account_name,
    p_purpose,
    p_server_attribute_code,
    p_is_active,
    NOW(),
    NOW()
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo tài khoản game thành công',
    'account_id', v_account_id,
    'account_name', v_account_name,
    'game_code', p_game_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo tài khoản game: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_game_account_direct(p_account_id uuid, p_game_code text, p_account_name text, p_purpose text DEFAULT 'INVENTORY'::text, p_server_attribute_code text DEFAULT NULL::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_exists BOOLEAN;
  v_account_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if account exists
  SELECT EXISTS(SELECT 1 FROM game_accounts WHERE id = p_account_id) INTO v_account_exists;

  IF NOT v_account_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy tài khoản game'
    );
  END IF;

  -- Get current account name for response
  SELECT account_name INTO v_account_name FROM game_accounts WHERE id = p_account_id;

  -- Update game account (this bypasses RLS due to SECURITY DEFINER)
  UPDATE game_accounts
  SET
    game_code = p_game_code,
    account_name = p_account_name,
    purpose = p_purpose,
    server_attribute_code = p_server_attribute_code,
    is_active = p_is_active,
    updated_at = NOW()
  WHERE id = p_account_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật tài khoản game thành công',
    'account_id', p_account_id,
    'account_name', v_account_name,
    'game_code', p_game_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật tài khoản game: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_game_account_direct(p_account_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_exists BOOLEAN;
  v_account_name TEXT;
  v_account_game_code TEXT;
  v_inventory_count INTEGER;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if account exists
  SELECT EXISTS(SELECT 1 FROM game_accounts WHERE id = p_account_id) INTO v_account_exists;

  IF NOT v_account_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy tài khoản game'
    );
  END IF;

  -- Get account info for response and inventory check
  SELECT account_name, game_code INTO v_account_name, v_account_game_code
  FROM game_accounts WHERE id = p_account_id;

  -- Check for existing inventory in inventory_pools
  SELECT COUNT(*) INTO v_inventory_count
  FROM inventory_pools
  WHERE game_account_id = p_account_id AND quantity > 0;

  IF v_inventory_count > 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không thể xóa tài khoản game vì vẫn còn tồn kho trong inventory pools. Vui lòng xóa hết tồn kho trước.',
      'inventory_count', v_inventory_count
    );
  END IF;

  -- Delete game account (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM game_accounts WHERE id = p_account_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa tài khoản game thành công',
    'account_id', p_account_id,
    'account_name', v_account_name,
    'game_code', v_account_game_code
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa tài khoản game: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_work_shift_direct(p_name text, p_start_time time without time zone, p_end_time time without time zone, p_description text DEFAULT NULL::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_shift_id UUID;
  v_shift_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new shift
  v_shift_id := gen_random_uuid();
  v_shift_name := COALESCE(p_name, 'Unnamed Shift');

  -- Insert new work shift (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO work_shifts (
    id,
    name,
    start_time,
    end_time,
    description,
    is_active,
    created_at,
    updated_at
  ) VALUES (
    v_shift_id,
    v_shift_name,
    p_start_time,
    p_end_time,
    p_description,
    p_is_active,
    NOW(),
    NOW()
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo ca làm việc thành công',
    'shift_id', v_shift_id,
    'shift_name', v_shift_name
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo ca làm việc: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_work_shift_direct(p_shift_id uuid, p_name text, p_start_time time without time zone, p_end_time time without time zone, p_description text DEFAULT NULL::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_shift_exists BOOLEAN;
  v_shift_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if shift exists
  SELECT EXISTS(SELECT 1 FROM work_shifts WHERE id = p_shift_id) INTO v_shift_exists;

  IF NOT v_shift_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy ca làm việc'
    );
  END IF;

  -- Get current shift name for response
  SELECT name INTO v_shift_name FROM work_shifts WHERE id = p_shift_id;

  -- Update work shift (this bypasses RLS due to SECURITY DEFINER)
  UPDATE work_shifts
  SET
    name = p_name,
    start_time = p_start_time,
    end_time = p_end_time,
    description = p_description,
    is_active = p_is_active,
    updated_at = NOW()
  WHERE id = p_shift_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật ca làm việc thành công',
    'shift_id', p_shift_id,
    'shift_name', v_shift_name
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật ca làm việc: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_work_shift_direct(p_shift_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_shift_exists BOOLEAN;
  v_shift_name TEXT;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if shift exists
  SELECT EXISTS(SELECT 1 FROM work_shifts WHERE id = p_shift_id) INTO v_shift_exists;

  IF NOT v_shift_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy ca làm việc'
    );
  END IF;

  -- Get shift name for response
  SELECT name INTO v_shift_name FROM work_shifts WHERE id = p_shift_id;

  -- Delete work shift (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM work_shifts WHERE id = p_shift_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa ca làm việc thành công',
    'shift_id', p_shift_id,
    'shift_name', v_shift_name
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa ca làm việc: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.create_shift_assignment_direct(p_game_account_id uuid, p_employee_profile_id uuid, p_shift_id uuid, p_channels_id uuid, p_currency_code text DEFAULT 'VND'::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_assignment_id UUID;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Generate UUID for new assignment
  v_assignment_id := gen_random_uuid();

  -- Insert new shift assignment (this bypasses RLS due to SECURITY DEFINER)
  INSERT INTO shift_assignments (
    id,
    game_account_id,
    employee_profile_id,
    shift_id,
    channels_id,
    currency_code,
    is_active,
    assigned_at
  ) VALUES (
    v_assignment_id,
    p_game_account_id,
    p_employee_profile_id,
    p_shift_id,
    p_channels_id,
    p_currency_code,
    p_is_active,
    NOW()
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Tạo phân công ca làm việc thành công',
    'assignment_id', v_assignment_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi tạo phân công ca làm việc: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_shift_assignment_direct(p_assignment_id uuid, p_game_account_id uuid, p_employee_profile_id uuid, p_shift_id uuid, p_channels_id uuid, p_currency_code text DEFAULT 'VND'::text, p_is_active boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_assignment_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if assignment exists
  SELECT EXISTS(SELECT 1 FROM shift_assignments WHERE id = p_assignment_id) INTO v_assignment_exists;

  IF NOT v_assignment_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy phân công ca làm việc'
    );
  END IF;

  -- Update shift assignment (this bypasses RLS due to SECURITY DEFINER)
  UPDATE shift_assignments
  SET
    game_account_id = p_game_account_id,
    employee_profile_id = p_employee_profile_id,
    shift_id = p_shift_id,
    channels_id = p_channels_id,
    currency_code = p_currency_code,
    is_active = p_is_active,
    assigned_at = NOW()
  WHERE id = p_assignment_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật phân công ca làm việc thành công',
    'assignment_id', p_assignment_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi cập nhật phân công ca làm việc: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_shift_assignment_direct(p_assignment_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_assignment_exists BOOLEAN;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Check if assignment exists
  SELECT EXISTS(SELECT 1 FROM shift_assignments WHERE id = p_assignment_id) INTO v_assignment_exists;

  IF NOT v_assignment_exists THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy phân công ca làm việc'
    );
  END IF;

  -- Delete shift assignment (this bypasses RLS due to SECURITY DEFINER)
  DELETE FROM shift_assignments WHERE id = p_assignment_id;

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Xóa phân công ca làm việc thành công',
    'assignment_id', p_assignment_id
  );
EXCEPTION
  WHEN OTHERS THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Lỗi khi xóa phân công ca làm việc: ' || SQLERRM
    );
END;
$function$;

-- Trạng thái tài khoản nhân viên (tab Hồ sơ của trang Quản lý).
CREATE OR REPLACE FUNCTION public.update_profile_status_direct(p_profile_id uuid, p_new_status text, p_change_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_old_status TEXT;
  v_updated_count INTEGER;
BEGIN
  PERFORM public.require_permission('admin:manage_roles');

  -- Get current status
  SELECT status INTO v_old_status FROM profiles WHERE id = p_profile_id;

  IF v_old_status IS NULL THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không tìm thấy profile'
    );
  END IF;

  -- Update status (this bypasses RLS due to SECURITY DEFINER)
  UPDATE profiles
  SET status = p_new_status, updated_at = NOW()
  WHERE id = p_profile_id
  RETURNING 1 INTO v_updated_count;

  IF v_updated_count = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', 'Không thể cập nhật trạng thái'
    );
  END IF;

  -- Log the change with reason
  INSERT INTO profile_status_logs (
    profile_id,
    old_status,
    new_status,
    change_reason,
    changed_by,
    created_at
  ) VALUES (
    p_profile_id,
    v_old_status,
    p_new_status,
    p_change_reason,
    auth.uid(),
    NOW()
  );

  RETURN jsonb_build_object(
    'success', true,
    'message', 'Cập nhật trạng thái thành công'
  );
END;
$function$;

-- 2b. Trang tiền tệ: mã quyền currency:* theo game của đơn, lĩnh vực CURRENCY ---------
-- Mã quyền lấy theo nút trên giao diện (src/composables/usePermissions.js,
-- src/components/currency/DataListCurrency.vue, src/App.vue). Chi tiết ở bảng quyền.

-- Thêm bằng chứng vào đơn, gọi từ trang Tạo đơn (src/pages/CurrencyCreateOrders.vue:1515, 2112).
CREATE OR REPLACE FUNCTION public.update_currency_order_proofs(p_order_id uuid, p_proofs jsonb)
 RETURNS TABLE(success boolean, message text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_order_exists BOOLEAN;
    v_current_user_id UUID;
    v_bot_profile_id UUID DEFAULT '3c6f63c0-6cc5-4e04-9ccc-c5b92a8868dc';  -- Bot (auto) profile ID
    v_existing_proofs JSONB;
    v_final_proofs JSONB;
    v_new_proof JSONB;
    v_index INTEGER;
BEGIN
    PERFORM public.require_permission('currency:create_orders',
        (SELECT jsonb_build_object('game_code', game_code, 'business_area_code', 'CURRENCY')
         FROM public.currency_orders WHERE id = p_order_id));

    -- Get current user profile ID for updated_by
    BEGIN
        SELECT id INTO v_current_user_id FROM get_current_profile_id();
    EXCEPTION WHEN OTHERS THEN
        -- Fixed: Add public.profiles prefix
        SELECT id INTO v_current_user_id FROM public.profiles ORDER BY created_at ASC LIMIT 1;
    END;

    -- Check if order exists
    SELECT EXISTS(SELECT 1 FROM public.currency_orders WHERE id = p_order_id)
    INTO v_order_exists;

    IF NOT v_order_exists THEN
        RETURN QUERY SELECT FALSE, 'Order not found';
        RETURN;
    END IF;

    -- Handle existing proofs - Append instead of replace
    v_existing_proofs := COALESCE(
        (SELECT proofs FROM public.currency_orders WHERE id = p_order_id),
        '[]'::jsonb
    );

    -- Ensure proofs is an array
    IF jsonb_typeof(v_existing_proofs) != 'array' THEN
        v_existing_proofs := '[]'::jsonb;
    END IF;

    -- Convert p_proofs to array if single object
    IF jsonb_typeof(p_proofs) != 'array' THEN
        p_proofs := jsonb_build_array(p_proofs);
    END IF;

    -- Process new proofs and ensure required fields
    v_final_proofs := '[]'::jsonb;

    FOR v_index IN 0..jsonb_array_length(p_proofs) - 1 LOOP
        v_new_proof := jsonb_extract_path(p_proofs, v_index::TEXT);

        -- Ensure required fields exist
        IF v_new_proof ? 'url' AND v_new_proof ? 'type' THEN
            -- Set uploaded_at and uploaded_by if not present
            IF NOT (v_new_proof ? 'uploaded_at') THEN
                v_new_proof := jsonb_set(v_new_proof, '{uploaded_at}', to_jsonb(NOW()));
            END IF;

            IF NOT (v_new_proof ? 'uploaded_by') THEN
                v_new_proof := jsonb_set(v_new_proof, '{uploaded_by}', to_jsonb(v_bot_profile_id));
            END IF;

            v_final_proofs := v_final_proofs || jsonb_build_array(v_new_proof);
        END IF;
    END LOOP;

    -- Append new proofs to existing proofs
    v_final_proofs := v_existing_proofs || v_final_proofs;

    -- Update order with appended proofs
    UPDATE public.currency_orders
    SET proofs = v_final_proofs,
        status = 'pending',
        submitted_at = NOW(),
        submitted_by = v_bot_profile_id,
        updated_at = NOW(),
        updated_by = v_current_user_id
    WHERE id = p_order_id;

    RETURN QUERY SELECT TRUE,
        format('Successfully added %s proof(s) to order', jsonb_array_length(v_final_proofs) - jsonb_array_length(v_existing_proofs));

EXCEPTION
    WHEN OTHERS THEN
        RETURN QUERY SELECT FALSE, 'Error updating order proofs: ' || SQLERRM;
END;
$function$;

-- Sửa thông tin khách hay nhà cung cấp. Helper updatePartyInfo
-- (src/composables/useSupplierCustomer.ts:334, 348) gọi hàm này nhưng chưa trang nào
-- dùng helper ấy. Khoá theo quyền tạo đơn currency vì hàm thuộc mảng currency.
CREATE OR REPLACE FUNCTION public.update_party_info(p_party_id uuid, p_name text DEFAULT NULL::text, p_contact_info jsonb DEFAULT NULL::jsonb, p_notes text DEFAULT NULL::text, p_channel_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(success boolean, party_id uuid, message text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_existing_party RECORD;
    v_has_changes BOOLEAN := FALSE;
BEGIN
    PERFORM public.require_permission('currency:create_orders',
        jsonb_build_object('game_code', (SELECT p.game_code FROM public.parties p WHERE p.id = p_party_id),
                           'business_area_code', 'CURRENCY'));

    -- Validate party exists
    SELECT * INTO v_existing_party
    FROM parties
    WHERE id = p_party_id;

    IF NOT FOUND THEN
        RETURN QUERY SELECT FALSE, NULL::UUID, 'Party not found';
        RETURN;
    END IF;

    -- Check for changes and update if needed
    IF p_name IS NOT NULL AND p_name != v_existing_party.name THEN
        UPDATE parties SET name = p_name WHERE id = p_party_id;
        v_has_changes := TRUE;
    END IF;

    IF p_contact_info IS NOT NULL AND p_contact_info != v_existing_party.contact_info THEN
        UPDATE parties SET contact_info = p_contact_info WHERE id = p_party_id;
        v_has_changes := TRUE;
    END IF;

    IF p_notes IS NOT NULL AND p_notes != v_existing_party.notes THEN
        UPDATE parties SET notes = p_notes WHERE id = p_party_id;
        v_has_changes := TRUE;
    END IF;

    IF p_channel_id IS NOT NULL AND p_channel_id != v_existing_party.channel_id THEN
        UPDATE parties SET channel_id = p_channel_id WHERE id = p_party_id;
        v_has_changes := TRUE;
    END IF;

    -- Update timestamp if any changes were made
    IF v_has_changes THEN
        UPDATE parties SET updated_at = NOW() WHERE id = p_party_id;
    END IF;

    RETURN QUERY SELECT
        TRUE,
        p_party_id,
        CASE WHEN v_has_changes
             THEN 'Party information updated successfully'
             ELSE 'No changes detected'
        END;
END;
$function$;

-- Huỷ đơn mua (src/pages/CurrencyOps.vue:1112). Nút huỷ dùng canCancelCurrencyOrders(game_code).
CREATE OR REPLACE FUNCTION public.cancel_purchase_order(p_order_id uuid, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(success boolean, message text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_order RECORD;
    v_current_user_id UUID;
BEGIN
    PERFORM public.require_permission('currency:cancel_orders',
        (SELECT jsonb_build_object('game_code', game_code, 'business_area_code', 'CURRENCY')
         FROM public.currency_orders WHERE id = p_order_id));

    -- Get current user (from parameter or auth)
    v_current_user_id := COALESCE(p_user_id, get_current_profile_id());

    -- Get order details
    SELECT * INTO v_order
    FROM currency_orders
    WHERE id = p_order_id;

    IF NOT FOUND THEN
        RETURN QUERY
        SELECT false, 'Order not found';
        RETURN;
    END IF;

    -- Only process purchase orders
    IF v_order.order_type != 'PURCHASE' THEN
        RETURN QUERY
        SELECT false, 'This function only handles purchase orders';
        RETURN;
    END IF;

    -- Only allow cancellation for certain statuses
    IF v_order.status IN ('completed', 'cancelled') THEN
        RETURN QUERY
        SELECT false, 'Order cannot be cancelled in current status: ' || v_order.status;
        RETURN;
    END IF;

    -- For purchase orders, we need to handle inventory if it was already processed
    IF v_order.inventory_pool_id IS NOT NULL AND v_order.status = 'delivered' THEN
        -- Rollback inventory pool - remove the quantity that was added
        UPDATE inventory_pools
        SET
            quantity = GREATEST(0, quantity - v_order.quantity),
            last_updated_at = NOW(),
            last_updated_by = v_current_user_id
        WHERE id = v_order.inventory_pool_id;

        RAISE LOG 'Rolled back inventory for cancelled purchase order %: pool_id=%s, quantity=%s',
            p_order_id, v_order.inventory_pool_id, v_order.quantity;
    END IF;

    -- Update order status to cancelled with timestamp
    UPDATE currency_orders
    SET
        status = 'cancelled',
        cancelled_at = NOW(),  -- Set cancellation timestamp
        updated_at = NOW(),
        updated_by = v_current_user_id
    WHERE id = p_order_id;

    RETURN QUERY
    SELECT true, 'Purchase order cancelled successfully';
    RETURN;
END;
$function$;

-- Hoàn tất đơn mua (src/composables/useCurrencyOps.js:396, qua OrderCompletionModal
-- mở từ CurrencyOps). Nút hoàn tất dùng canCompleteCurrencyOrders(game_code).
CREATE OR REPLACE FUNCTION public.complete_purchase_order_wac(p_order_id uuid, p_completed_by uuid DEFAULT NULL::uuid, p_proofs text[] DEFAULT NULL::text[], p_channel_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(success boolean, message text, details jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_order RECORD;
    v_user_id UUID;
    v_existing_proofs JSONB;
    v_new_payment_proofs JSONB;
    v_final_proofs JSONB;
BEGIN
    PERFORM public.require_permission('currency:complete_orders',
        (SELECT jsonb_build_object('game_code', game_code, 'business_area_code', 'CURRENCY')
         FROM public.currency_orders WHERE id = p_order_id));

    -- Get user ID from parameter or current profile
    IF p_completed_by IS NOT NULL THEN
        v_user_id := p_completed_by;
    ELSE
        v_user_id := get_current_profile_id();
    END IF;

    -- Get order info - should already be delivered
    SELECT * INTO v_order FROM currency_orders
    WHERE id = p_order_id AND order_type = 'PURCHASE' AND status = 'delivered';

    IF NOT FOUND THEN
        RETURN QUERY SELECT FALSE, 'Purchase order not found or not delivered yet. Use receive function first.', NULL::JSONB;
        RETURN;
    END IF;

    -- Get existing proofs from order
    v_existing_proofs := COALESCE(v_order.proofs, '{}'::jsonb);

    -- Build new payment proofs array from p_proofs parameter
    v_new_payment_proofs := '[]'::jsonb;

    -- Add new payment proofs from parameter
    IF p_proofs IS NOT NULL THEN
        FOR i IN 1..array_length(p_proofs, 1) LOOP
            v_new_payment_proofs := v_new_payment_proofs ||
                jsonb_build_object(
                    'type', 'payment',
                    'url', p_proofs[i],
                    'uploaded_at', NOW()::text
                );
        END LOOP;
    END IF;

    -- Merge existing proofs with new payment proofs
    v_final_proofs := v_existing_proofs || v_new_payment_proofs;

    -- Update order status to completed with completion timestamp
    UPDATE currency_orders SET
        status = 'completed',
        completed_at = NOW(),  -- Set completion timestamp
        proofs = v_final_proofs,
        updated_at = NOW(),
        updated_by = v_user_id
    WHERE id = p_order_id;

    -- Return success result
    RETURN QUERY SELECT TRUE,
        format('Purchase order completed! %s payment proof(s) uploaded. Order: %s',
               jsonb_array_length(v_new_payment_proofs),
               COALESCE(v_order.order_number, p_order_id::TEXT)
        ),
        jsonb_build_object(
            'order_id', p_order_id,
            'order_number', v_order.order_number,
            'status', 'completed',
            'completed_at', NOW(),
            'new_payment_proofs_count', jsonb_array_length(v_new_payment_proofs),
            'total_proofs_count', jsonb_array_length(v_final_proofs),
            'inventory_pool_id', v_order.inventory_pool_id  -- Reference to existing pool
        );

EXCEPTION
    WHEN OTHERS THEN
        -- Rollback any changes and return error
        RAISE WARNING 'Error in complete_purchase_order_wac: %', SQLERRM;
        RETURN QUERY SELECT FALSE, 'Error completing purchase order: ' || SQLERRM, NULL::JSONB;
END;
$function$;

-- Hoàn tất đơn bán (src/components/currency/OrderCompletionModal.vue:591, 715).
-- Kiểm tra cũ (vai trò của p_user_id do client gửi) giữ nguyên phía sau.
CREATE OR REPLACE FUNCTION public.complete_sale_order_v2(p_order_id uuid, p_user_id uuid)
 RETURNS TABLE(success boolean, message text, order_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_order RECORD;
    v_user_role TEXT;
    v_has_delivery_proof BOOLEAN := FALSE;
BEGIN
    PERFORM public.require_permission('currency:complete_orders',
        (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY')
         FROM public.currency_orders co WHERE co.id = p_order_id));

    -- Get order information
    SELECT * INTO v_order FROM currency_orders WHERE id = p_order_id;

    IF v_order IS NULL THEN
        RETURN QUERY SELECT false, 'Order not found', NULL::UUID;
        RETURN;
    END IF;

    -- Check if order type is SALE
    IF v_order.order_type != 'SALE' THEN
        RETURN QUERY SELECT false, 'Order is not a sale order', NULL::UUID;
        RETURN;
    END IF;

    -- Check if order is in delivered status
    IF v_order.status != 'delivered' THEN
        RETURN QUERY SELECT false, 'Order must be in delivered status to complete', NULL::UUID;
        RETURN;
    END IF;

    -- Get user role if user_id provided
    IF p_user_id IS NOT NULL THEN
        SELECT r.code INTO v_user_role
        FROM user_role_assignments ura
        JOIN roles r ON ura.role_id = r.id
        WHERE ura.user_id = p_user_id
        LIMIT 1;
    END IF;

    -- Check if user is admin/mod/manager/leader or created the order
    IF p_user_id IS NOT NULL AND (
        v_user_role IN ('admin', 'mod', 'manager', 'leader') OR
        v_order.created_by = p_user_id OR
        v_order.assigned_to = p_user_id
    ) THEN
        -- Check if delivery proof exists
        SELECT EXISTS (
            SELECT 1 FROM jsonb_array_elements(v_order.proofs) elem
            WHERE elem->>'type' = 'delivery'
        ) INTO v_has_delivery_proof;

        IF NOT v_has_delivery_proof THEN
            RETURN QUERY SELECT false, 'Delivery proof is required to complete sale order', NULL::UUID;
            RETURN;
        END IF;

        -- Update order status
        UPDATE currency_orders SET
            status = 'completed',
            completed_at = NOW(),
            updated_at = NOW()
        WHERE id = p_order_id;

        RETURN QUERY SELECT true, 'Sale order completed successfully', p_order_id;
        RETURN;
    END IF;

    RETURN QUERY SELECT false, 'Permission denied', NULL::UUID;
END;
$function$;

-- 2c. Trang Service – Boosting: orders:view_all theo game của đơn, lĩnh vực SERVICE ----
-- Hai nút dưới đây không có điều kiện quyền riêng trên giao diện. Quyền dùng ở đây là
-- quyền mở trang (src/App.vue: hasPermission('orders:view_all', DIABLO_4/SERVICE)).
-- Mọi vai khác Trial đều có quyền này. Xem câu hỏi trong bảng quyền.

CREATE OR REPLACE FUNCTION public.toggle_customer_playing(p_order_id uuid, p_enable_customer_playing boolean, p_current_user_id uuid)
 RETURNS TABLE(success boolean, message text, new_status text, new_deadline timestamp with time zone)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    -- <<< SỬA LỖI 1: Loại bỏ v_order_record, thay bằng các biến đơn giản >>>
    v_paused_at timestamptz;
    v_order_line_id uuid;
    v_current_status text;
    v_current_deadline timestamptz;
    v_new_deadline timestamptz;
    v_now timestamptz := now();
    v_service_type text;
BEGIN
    PERFORM public.require_permission('orders:view_all',
        (SELECT jsonb_build_object('game_code', o.game_code, 'business_area_code', 'SERVICE')
         FROM public.orders o WHERE o.id = p_order_id));

    -- <<< SỬA LỖI 2: Cập nhật lại câu lệnh SELECT ... INTO ... >>>
    SELECT
        o.status,
        ol.deadline_to,
        COALESCE(
            (SELECT a.name FROM product_variant_attributes pva JOIN attributes a ON pva.attribute_id = a.id WHERE pva.variant_id = ol.variant_id AND a.type = 'SERVICE_TYPE' LIMIT 1),
            'Unknown'
        ),
        ol.paused_at,
        ol.id
    INTO
        v_current_status,
        v_current_deadline,
        v_service_type,
        v_paused_at,
        v_order_line_id
    FROM orders o
    JOIN order_lines ol ON o.id = ol.order_id
    WHERE o.id = p_order_id
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN QUERY SELECT false, 'Đơn hàng không tồn tại'::text, NULL::text, NULL::timestamp with time zone;
        RETURN;
    END IF;

    -- Sử dụng v_order_line_id đã lấy được để kiểm tra phiên làm việc
    IF p_enable_customer_playing THEN
        PERFORM 1 FROM public.work_sessions
        WHERE order_line_id = v_order_line_id AND ended_at IS NULL;
        IF FOUND THEN
            RETURN QUERY SELECT false, 'Không thể bật chế độ khách chơi khi đang có phiên làm việc hoạt động.'::text, NULL::text, NULL::timestamptz;
            RETURN;
        END IF;
    END IF;

    -- Logic còn lại giữ nguyên
    IF v_service_type = 'Selfplay' THEN
        RETURN QUERY SELECT false, 'Chỉ áp dụng cho đơn hàng pilot'::text, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF v_current_status NOT IN ('in_progress', 'pending_pilot', 'customer_playing') THEN
        RETURN QUERY SELECT false, 'Chỉ áp dụng cho đơn hàng đang thực hiện'::text, NULL::text, NULL::timestamptz;
        RETURN;
    END IF;

    IF p_enable_customer_playing THEN
        UPDATE order_lines SET paused_at = v_now WHERE id = v_order_line_id;
        UPDATE orders SET status = 'customer_playing', updated_at = v_now WHERE id = p_order_id;
        PERFORM public.update_pilot_cycle_warning(v_order_line_id);
        RETURN QUERY SELECT true, 'Đã chuyển sang trạng thái Khách chơi'::text, 'customer_playing'::text, v_current_deadline;
        RETURN;
    ELSE
        -- <<< SỬA LỖI 3: Thay thế v_order_record.paused_at bằng v_paused_at >>>
        IF v_paused_at IS NOT NULL AND v_current_deadline IS NOT NULL THEN
            v_new_deadline := v_current_deadline + (v_now - v_paused_at);
        ELSE
            v_new_deadline := v_current_deadline;
        END IF;

        UPDATE order_lines SET paused_at = CASE WHEN EXISTS (SELECT 1 FROM work_sessions WHERE order_line_id = v_order_line_id AND ended_at IS NULL) THEN NULL ELSE v_now END WHERE id = v_order_line_id;
        UPDATE orders SET status = 'pending_pilot', updated_at = v_now WHERE id = p_order_id;
        UPDATE order_lines SET deadline_to = v_new_deadline WHERE id = v_order_line_id;
        PERFORM public.update_pilot_cycle_warning(v_order_line_id);
        PERFORM public.check_and_reset_pilot_cycle(v_order_line_id);
        RETURN QUERY SELECT true, 'Đã tiếp tục thực hiện đơn hàng'::text, 'pending_pilot'::text, v_new_deadline;
        RETURN;
    END IF;
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_order_line_machine_info_v1(p_line_id uuid, p_machine_info text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
    PERFORM public.require_permission('orders:view_all',
        (SELECT jsonb_build_object('game_code', o.game_code, 'business_area_code', 'SERVICE')
         FROM public.order_lines ol JOIN public.orders o ON o.id = ol.order_id
         WHERE ol.id = p_line_id));

    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION 'Authentication required.';
    END IF;
    UPDATE public.order_lines
    SET machine_info = p_machine_info
    WHERE id = p_line_id;
END;
$function$;

-- 3. 9 hàm loại B dài: chèn dòng PERFORM vào thân hàm đang chạy trên prod ---------------
-- Thân các hàm này dài 6–10 nghìn ký tự nên KHÔNG chép nguyên vào đây. Mục 0 đã khoá
-- md5 thân hàm. Khối dưới lấy pg_get_functiondef, chèn đúng một dòng sau chữ BEGIN
-- đầu tiên của thân hàm (DECLARE của 9 hàm này không chứa chữ BEGIN, đã kiểm tra),
-- tự so lại kết quả rồi EXECUTE. Muốn xem bản đầy đủ trước khi chạy thì chạy:
--   SELECT pg_get_functiondef('public.assign_purchase_order(uuid)'::regprocedure);

DO $inj$
DECLARE
    r record;
    v_def text;
    v_new text;
    v_line text;
BEGIN
    FOR r IN
        SELECT * FROM (VALUES
            -- Trang Tạo đơn (CurrencyCreateOrders.vue), menu cần currency:create_orders
            ('public.create_currency_sell_order_draft(uuid,numeric,text,text,uuid,uuid,text,text,text,text,jsonb,uuid,text,timestamp with time zone,text,numeric,text)',
             $g$PERFORM public.require_permission('currency:create_orders', jsonb_build_object('game_code', p_game_code, 'business_area_code', 'CURRENCY'));$g$),
            ('public.create_currency_purchase_order_draft(uuid,numeric,numeric,text,text,text,uuid,text,text,text,text,integer,uuid)',
             $g$PERFORM public.require_permission('currency:create_orders', jsonb_build_object('game_code', p_game_code, 'business_area_code', 'CURRENCY'));$g$),
            ('public.assign_sell_order_with_inventory_v2(uuid,uuid,text)',
             $g$PERFORM public.require_permission('currency:create_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_order_id));$g$),
            ('public.assign_purchase_order(uuid)',
             $g$PERFORM public.require_permission('currency:create_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_purchase_order_id));$g$),
            -- Trang Vận hành (CurrencyOps.vue, DataListCurrency.vue)
            ('public.cancel_sell_order_with_inventory_rollback(uuid,uuid)',
             $g$PERFORM public.require_permission('currency:cancel_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_order_id));$g$),
            ('public.confirm_purchase_order_receiving_v2(uuid,uuid,jsonb)',
             $g$PERFORM public.require_permission('currency:receive_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_order_id));$g$),
            ('public.process_sell_order_delivery(uuid,jsonb,uuid)',
             $g$PERFORM public.require_permission('currency:deliver_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_order_id));$g$),
            ('public.create_exchange_currency_order(uuid,uuid,uuid,numeric,uuid,numeric,text)',
             $g$PERFORM public.require_permission('currency:exchange_orders', (SELECT jsonb_build_object('game_code', ga.game_code, 'business_area_code', 'CURRENCY') FROM public.game_accounts ga WHERE ga.id = p_game_account_id));$g$),
            ('public.complete_exchange_currency_order(uuid,uuid,jsonb)',
             $g$PERFORM public.require_permission('currency:exchange_orders', (SELECT jsonb_build_object('game_code', co.game_code, 'business_area_code', 'CURRENCY') FROM public.currency_orders co WHERE co.id = p_order_id));$g$)
        ) AS t(sig, guard)
    LOOP
        v_def  := pg_get_functiondef(r.sig::regprocedure);
        v_line := E'\n    ' || r.guard;
        v_new  := regexp_replace(v_def, '(AS \$function\$.*?\mBEGIN\M)', E'\\1' || v_line, 'i');

        IF v_new = v_def OR replace(v_new, v_line, '') <> v_def THEN
            RAISE EXCEPTION 'Không chèn được dòng kiểm tra quyền vào %', r.sig;
        END IF;

        EXECUTE v_new;
    END LOOP;
END;
$inj$;

-- 3b. 37 hàm loại B: bỏ quyền gọi của anon và PUBLIC --------------------------------
-- require_permission đã chặn mọi role khác authenticated, bước này chỉ để bớt bề mặt.
-- authenticated và service_role được cấp lại rõ ràng để không phụ thuộc PUBLIC.

DO $acl$
DECLARE
    v_sig text;
BEGIN
    FOREACH v_sig IN ARRAY ARRAY[
        'public.cancel_purchase_order(uuid,uuid)',
        'public.complete_purchase_order_wac(uuid,uuid,text[],uuid)',
        'public.complete_sale_order_v2(uuid,uuid)',
        'public.create_business_process_direct(text,text,text,boolean,uuid,uuid,text,uuid,text)',
        'public.create_channel_direct(text,text,text,text,text,boolean,uuid)',
        'public.create_fee_direct(text,text,text,text,numeric,text,boolean,uuid)',
        'public.create_game_account_direct(text,text,text,text,boolean)',
        'public.create_shift_assignment_direct(uuid,uuid,uuid,uuid,text,boolean)',
        'public.create_work_shift_direct(text,time without time zone,time without time zone,text,boolean)',
        'public.delete_business_process_direct(uuid)',
        'public.delete_channel_direct(uuid)',
        'public.delete_fee_direct(uuid)',
        'public.delete_game_account_direct(uuid)',
        'public.delete_process_fee_mappings_direct(uuid)',
        'public.delete_shift_assignment_direct(uuid)',
        'public.delete_work_shift_direct(uuid)',
        'public.insert_process_fee_mappings_direct(uuid,uuid[])',
        'public.toggle_customer_playing(uuid,boolean,uuid)',
        'public.update_business_process_direct(uuid,text,text,text,boolean,uuid,text,uuid,text)',
        'public.update_channel_direct(uuid,text,text,text,text,text,boolean,uuid)',
        'public.update_currency_order_proofs(uuid,jsonb)',
        'public.update_fee_direct(uuid,text,text,text,text,numeric,text,boolean)',
        'public.update_game_account_direct(uuid,text,text,text,text,boolean)',
        'public.update_order_line_machine_info_v1(uuid,text)',
        'public.update_party_info(uuid,text,jsonb,text,uuid)',
        'public.update_profile_status_direct(uuid,text,text)',
        'public.update_shift_assignment_direct(uuid,uuid,uuid,uuid,uuid,text,boolean)',
        'public.update_work_shift_direct(uuid,text,time without time zone,time without time zone,text,boolean)',
        'public.assign_purchase_order(uuid)',
        'public.assign_sell_order_with_inventory_v2(uuid,uuid,text)',
        'public.cancel_sell_order_with_inventory_rollback(uuid,uuid)',
        'public.complete_exchange_currency_order(uuid,uuid,jsonb)',
        'public.confirm_purchase_order_receiving_v2(uuid,uuid,jsonb)',
        'public.create_currency_purchase_order_draft(uuid,numeric,numeric,text,text,text,uuid,text,text,text,text,integer,uuid)',
        'public.create_currency_sell_order_draft(uuid,numeric,text,text,uuid,uuid,text,text,text,text,jsonb,uuid,text,timestamp with time zone,text,numeric,text)',
        'public.create_exchange_currency_order(uuid,uuid,uuid,numeric,uuid,numeric,text)',
        'public.process_sell_order_delivery(uuid,jsonb,uuid)'
    ]
    LOOP
        EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', v_sig::regprocedure);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', v_sig::regprocedure);
    END LOOP;
END;
$acl$;

-- 4. Loại C: không ai gọi qua API, thu hồi EXECUTE -------------------------------------
-- Frontend trên origin/main không có lời gọi nào chạy được tới các hàm dưới đây
-- (git grep tên hàm trong src/, kể cả helper callRPC), log API 24 giờ (05/12/2026)
-- không có lần gọi nào. Vài tên vẫn còn trong src/ nhưng là code chết hoặc gọi bản
-- khác: create_currency_order (useCurrencyOps.js, hàm không ai dùng),
-- admin_update_permissions_for_role (RoleManagement.vue gọi bản 2 tham số, ở đây chỉ
-- thu hồi bản 0 tham số). Gồm hàm phụ chỉ hàm khác hay trigger gọi, 2 hàm
-- cron (chạy bằng postgres), hàm cũ không còn dùng, và 15 hàm "hỏng" (bản 0 tham số
-- tham chiếu biến không tồn tại, hoặc ghi vào cột/bảng đã xoá).
-- Bốn hàm admin_rebase_item_progress_v1, resolve_service_report_v1,
-- submit_order_review_v1, update_action_proofs_v1 có tên trong frontend nhưng prod
-- chỉ có bản 0 tham số, frontend gọi kèm tham số nên lời gọi vốn đã lỗi. Thu hồi
-- không đổi gì với người dùng.

REVOKE EXECUTE ON FUNCTION public.admin_rebase_item_progress_v1() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.admin_update_permissions_for_role() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.admin_update_user_assignments() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.admin_update_user_status() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.auto_assign_buy_order(uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.auto_create_inventory_pools_records() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.auto_create_inventory_records() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.cancel_currency_order(uuid,uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.check_and_reset_pilot_cycle(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.complete_sell_order_with_profit_calculation() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.complete_sell_order_with_profit_calculation(uuid,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_currency_exchange_order(uuid,numeric,numeric,text,uuid,numeric,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_currency_order(uuid,uuid,text,text,numeric,numeric,text,timestamp with time zone) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_currency_purchase_order(uuid,numeric,numeric,text,text,text,uuid,text,text,text,text,integer,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_currency_sell_order(uuid,numeric,text,text,uuid,uuid,text,text,text,text,jsonb,uuid,text,timestamp with time zone,text,numeric,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_direct_currency_exchange(text,uuid,uuid,uuid,numeric,numeric,numeric,uuid,uuid,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_service_sale_with_exchange(text,uuid,uuid,numeric,numeric,uuid,uuid,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.create_shift_alert() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.fetch_exchange_rates_direct() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.find_best_pool_in_currency_with_channel_rotation(text,text,uuid,numeric,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.find_best_pool_with_account_rotation(text,text,uuid,numeric,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_next_available_stock_trader(uuid,date) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_next_available_trader(text,text,uuid,date) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_next_employee_round_robin(uuid,text,uuid,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_next_pool_round_robin(text,uuid,uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_or_create_assignment_tracker(uuid,text,uuid,text,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.handle_game_account_status_change_for_pools(uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.initialize_account_channel_rotation_tracker(text,text,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.initialize_account_currency_rotation_tracker(text,text,uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.initialize_account_first_rotation_tracker(text,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.manually_assign_order() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.manually_assign_order(uuid,boolean) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.migrate_parties_contact_info() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.migrate_to_account_first_rotation(text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.process_sell_order_final(uuid,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.reserve_inventory_pool(uuid,numeric) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.reset_eligible_pilot_cycles() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.resolve_service_report_v1() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.simple_exchange_rate_cron() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.submit_and_assign_sell_order(uuid,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.submit_order_review_v1() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.submit_sell_order_with_assignment(uuid,jsonb) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.tr_audit_row_v1() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_action_proofs_v1() FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_channel_rotation_tracker_with_detection(text,uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_currency_rotation_tracker_with_detection(text,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_delivery_proof(uuid,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_inventory_pool_rotation_tracker(uuid,text,uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_pilot_cycle_warning(uuid) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.update_profile_status(uuid,text,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.validate_and_refresh_assignment_tracker(uuid,text,uuid,text,text,text) FROM PUBLIC, anon, authenticated;

-- 5. Ba hàm currency v1 kiểm tra bằng mã quyền không có trong bảng permissions
-- ('currency:complete', 'currency:start', 'currency:assign'), nên vốn đã từ chối mọi
-- người, kể cả admin. Currency đang tạm tắt (quyết định 05/12/2026), nên thu hồi như
-- loại C. Nếu sau này mở lại thì sửa mã quyền (đuôi _orders) và thêm ngữ cảnh CURRENCY.

REVOKE EXECUTE ON FUNCTION public.complete_currency_order_v1(uuid,text,text[]) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.start_currency_order_v1(uuid,text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.assign_currency_order_v1(uuid,uuid,text) FROM PUBLIC, anon, authenticated;

COMMIT;

-- Sau khi chạy, đo lại:
-- 1) Không còn hàm ghi dữ liệu nào authenticated gọi được mà không kiểm tra:
--    SELECT p.oid::regprocedure FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
--    WHERE n.nspname = 'public' AND p.prosecdef AND p.prorettype <> 'trigger'::regtype
--      AND has_function_privilege('authenticated', p.oid, 'EXECUTE')
--      AND p.prosrc ~* '\m(insert|update|delete)\M'
--      AND p.prosrc !~* '(has_permission|require_permission)';
--    Kỳ vọng chỉ còn get_current_profile_id() (loại A).
-- 2) Đăng nhập bằng tài khoản Trial, gọi thử /rest/v1/rpc/update_profile_status_direct,
--    kỳ vọng lỗi 42501 hay success=false.
-- 3) Theo dõi log API 24 giờ: lỗi 42501 và success=false "không có quyền" từ nhân viên thật.
