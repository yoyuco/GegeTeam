-- Chặn tài khoản thường (kể cả Trial tự đăng ký) tự gán vai trò cho mình,
-- và ghi lịch sử mọi thay đổi vai trò, quyền vào public.audit_logs.
--
-- BỐI CẢNH (05/12/2026): migration này đóng lỗ mà migration 20260919_0030 đã ghi ở mục
-- "CÒN TỒN": 4 hàm SECURITY DEFINER dưới đây không kiểm tra người gọi, nên bất kỳ
-- tài khoản nào đã đăng nhập cũng gọi được qua /rest/v1/rpc:
--
--   assign_role_to_user(...)               -> tự gán Admin cho mình
--   remove_role_from_user(...)             -> gỡ vai trò của admin khác
--   admin_update_permissions_for_role(...) -> thêm mọi quyền vào vai trò Trial
--   add_vault_secret(...)                  -> ghi vào Vault
--
-- RLS của user_role_assignments, role_permissions đã đúng (cần admin:manage_roles),
-- nhưng hàm SECURITY DEFINER chạy bằng role postgres nên vượt qua RLS.
--
-- CÁCH SỬA:
--   1. Hàm require_permission(code): ném lỗi 42501 nếu người gọi qua API không có
--      quyền. Gọi thẳng trong DB (cron, SQL editor, không có JWT) và service_role
--      được cho qua, vì hai đường này vốn đã vượt RLS.
--   2. Ba hàm vai trò gọi require_permission('admin:manage_roles') ở dòng đầu.
--      Đây cũng là quyền mà giao diện dùng để hiện trang quản lý vai trò
--      (src/pages/Manager.vue, src/pages/RoleManagement.vue). Đo 05/12/2026:
--      quyền này thuộc vai admin và mod, gán toàn cục cho 4 người, nên không ai
--      đang quản lý vai trò bị chặn.
--   3. add_vault_secret: thu hồi EXECUTE của authenticated. Frontend không gọi,
--      không hàm hay cron nào gọi (đo bằng pg_proc.prosrc và cron.job).
--   4. Trigger ghi lịch sử trên user_role_assignments, role_permissions, roles,
--      permissions. Hàm tr_audit_row_v1 có sẵn trả về text chứ không phải
--      trigger nên không gắn được, vì vậy viết hàm mới. Mỗi dòng log có actor
--      (auth.uid), vai trò JWT, IP và user agent của request để lần dấu về sau.
--
-- Sửa kèm: remove_role_from_user dùng `RETURNING 1 INTO v_deleted_count`, khi
-- không xoá được dòng nào thì biến là NULL chứ không phải 0, nên nhánh báo
-- "Không tìm thấy" không bao giờ chạy. Đổi sang kiểm tra NOT FOUND.

BEGIN;

-- 1. Hàm kiểm tra quyền dùng chung ------------------------------------------------

CREATE OR REPLACE FUNCTION public.require_permission(p_permission_code text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_jwt_role text := nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role';
BEGIN
    -- Không có JWT: gọi thẳng trong DB bằng role postgres (cron, SQL editor, migration).
    -- service_role: đã vượt RLS sẵn, chặn ở đây không thêm an toàn.
    IF v_jwt_role IS NULL OR v_jwt_role = 'service_role' THEN
        RETURN;
    END IF;

    IF v_jwt_role <> 'authenticated'
       OR auth.uid() IS NULL
       OR NOT public.has_permission(p_permission_code) THEN
        RAISE EXCEPTION 'Bạn không có quyền thực hiện thao tác này (cần quyền %)', p_permission_code
            USING ERRCODE = '42501';
    END IF;
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.require_permission(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.require_permission(text) TO authenticated, service_role;

-- 2. Ba hàm vai trò: giữ nguyên thân hàm đang chạy trên prod, thêm dòng kiểm tra quyền --

CREATE OR REPLACE FUNCTION public.assign_role_to_user(
    p_user_id uuid,
    p_role_id uuid,
    p_game_attribute_id uuid DEFAULT NULL::uuid,
    p_business_area_attribute_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_assignment_id uuid;
    v_role_name TEXT;
BEGIN
    PERFORM public.require_permission('admin:manage_roles');

    -- Get role name for message
    SELECT name INTO v_role_name FROM roles WHERE id = p_role_id;

    IF v_role_name IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Vai trò không tồn tại'
        );
    END IF;

    -- Check if assignment already exists (exact match including NULL handling)
    -- Use IS NOT DISTINCT FROM to properly handle NULL values comparison
    SELECT id INTO v_assignment_id
    FROM user_role_assignments
    WHERE user_id = p_user_id
      AND role_id = p_role_id
      AND game_attribute_id IS NOT DISTINCT FROM p_game_attribute_id
      AND business_area_attribute_id IS NOT DISTINCT FROM p_business_area_attribute_id;

    IF v_assignment_id IS NOT NULL THEN
        -- Assignment already exists for this exact combination
        RETURN jsonb_build_object(
            'success', false,
            'message', format('Phân quyền này đã tồn tại (User: %s, Role: %s, Game: %s, Lĩnh vực: %s)',
                COALESCE((SELECT display_name FROM profiles WHERE id = p_user_id), 'Unknown'),
                v_role_name,
                COALESCE((SELECT name FROM attributes WHERE id = p_game_attribute_id), 'Tất cả'),
                COALESCE((SELECT name FROM attributes WHERE id = p_business_area_attribute_id), 'Tất cả')
            )
        );
    END IF;

    -- Create new assignment
    INSERT INTO user_role_assignments (user_id, role_id, game_attribute_id, business_area_attribute_id)
    VALUES (p_user_id, p_role_id, p_game_attribute_id, p_business_area_attribute_id)
    RETURNING id INTO v_assignment_id;

    -- Return success result
    RETURN jsonb_build_object(
        'success', true,
        'message', 'Đã gán vai trò thành công',
        'assignment_id', v_assignment_id
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.remove_role_from_user(p_assignment_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
    PERFORM public.require_permission('admin:manage_roles');

    DELETE FROM user_role_assignments
    WHERE id = p_assignment_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', 'Không tìm thấy phân quyền để xóa'
        );
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'message', 'Đã xóa vai trò thành công'
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.admin_update_permissions_for_role(p_role_id uuid, p_permission_ids uuid[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    current_permission_id UUID;
BEGIN
    PERFORM public.require_permission('admin:manage_roles');

    -- Validate inputs
    IF p_role_id IS NULL THEN
        RAISE EXCEPTION 'Role ID cannot be null';
    END IF;

    IF p_permission_ids IS NULL THEN
        RAISE EXCEPTION 'Permission IDs array cannot be null';
    END IF;

    -- Check if role exists
    IF NOT EXISTS (SELECT 1 FROM roles WHERE id = p_role_id) THEN
        RAISE EXCEPTION 'Role with ID % does not exist', p_role_id;
    END IF;

    -- Remove all existing permissions for the role
    DELETE FROM role_permissions WHERE role_id = p_role_id;

    -- Insert new permissions if any are provided
    IF array_length(p_permission_ids, 1) > 0 THEN
        FOREACH current_permission_id IN ARRAY p_permission_ids
        LOOP
            IF EXISTS (SELECT 1 FROM permissions WHERE id = current_permission_id) THEN
                INSERT INTO role_permissions (role_id, permission_id)
                VALUES (p_role_id, current_permission_id);
            END IF;
        END LOOP;
    END IF;
END;
$function$;

-- CREATE OR REPLACE giữ nguyên ACL cũ (postgres, authenticated, service_role).

-- 3. add_vault_secret: không ai dùng qua API ------------------------------------------

REVOKE EXECUTE ON FUNCTION public.add_vault_secret(text, text) FROM PUBLIC, anon, authenticated;

-- 4. Ghi lịch sử thay đổi vai trò và quyền ------------------------------------------

CREATE OR REPLACE FUNCTION public.tr_audit_access_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_claims  jsonb := nullif(current_setting('request.jwt.claims', true), '')::jsonb;
    v_headers jsonb := nullif(current_setting('request.headers', true), '')::jsonb;
    v_old     jsonb := CASE WHEN TG_OP IN ('UPDATE', 'DELETE') THEN to_jsonb(OLD) END;
    v_new     jsonb := CASE WHEN TG_OP IN ('UPDATE', 'INSERT') THEN to_jsonb(NEW) END;
    v_sub     text  := v_claims ->> 'sub';
    v_id      text  := coalesce(v_new, v_old) ->> 'id';
    v_uuid_re text  := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
BEGIN
    INSERT INTO public.audit_logs (actor, entity, entity_id, table_name, action, op, row_old, row_new, ctx)
    VALUES (
        CASE WHEN v_sub ~ v_uuid_re THEN v_sub::uuid END,
        TG_TABLE_SCHEMA || '.' || TG_TABLE_NAME,
        CASE WHEN v_id ~ v_uuid_re THEN v_id::uuid END,
        TG_TABLE_NAME,
        lower(TG_OP),
        TG_OP,
        v_old,
        v_new,
        jsonb_strip_nulls(jsonb_build_object(
            'jwt_role',   v_claims ->> 'role',
            'session_id', v_claims ->> 'session_id',
            'ip',         coalesce(v_headers ->> 'cf-connecting-ip', v_headers ->> 'x-real-ip', v_headers ->> 'x-forwarded-for'),
            'user_agent', v_headers ->> 'user-agent',
            'db_user',    session_user
        ))
    );
    RETURN NULL; -- trigger AFTER, giá trị trả về bị bỏ qua
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.tr_audit_access_change() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_audit_access_change ON public.user_role_assignments;
CREATE TRIGGER trg_audit_access_change
    AFTER INSERT OR UPDATE OR DELETE ON public.user_role_assignments
    FOR EACH ROW EXECUTE FUNCTION public.tr_audit_access_change();

DROP TRIGGER IF EXISTS trg_audit_access_change ON public.role_permissions;
CREATE TRIGGER trg_audit_access_change
    AFTER INSERT OR UPDATE OR DELETE ON public.role_permissions
    FOR EACH ROW EXECUTE FUNCTION public.tr_audit_access_change();

DROP TRIGGER IF EXISTS trg_audit_access_change ON public.roles;
CREATE TRIGGER trg_audit_access_change
    AFTER INSERT OR UPDATE OR DELETE ON public.roles
    FOR EACH ROW EXECUTE FUNCTION public.tr_audit_access_change();

DROP TRIGGER IF EXISTS trg_audit_access_change ON public.permissions;
CREATE TRIGGER trg_audit_access_change
    AFTER INSERT OR UPDATE OR DELETE ON public.permissions
    FOR EACH ROW EXECUTE FUNCTION public.tr_audit_access_change();

COMMIT;
