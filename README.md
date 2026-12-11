# Xì Dách Online

Game Xì Dách nhiều người, một phòng duy nhất, đăng nhập bằng tài khoản được cấp, ghi sổ nợ theo từng cặp cái – con, có voice chat và avatar hài hước.
Chỉ chơi vui: tiền mỗi lượt cố định (mặc định 10.000đ), game chỉ ghi sổ, không thanh toán tiền thật.

## Cấu trúc
- `index.html` – giao diện + logic client (chạy được trên GitHub Pages)
- `config.js` – URL và anon key của Supabase
- `supabase/schema.sql` – bảng, phân quyền (RLS) và toàn bộ luật chơi chạy phía server
- `solo.html` – bản chơi 1 mình với máy (không cần Supabase)

## Cài đặt
1. Tạo dự án trên https://supabase.com.
2. **SQL Editor** → dán toàn bộ `supabase/schema.sql` → Run.
3. **Authentication → Providers → Email**: tắt "Allow new users to sign up" (chỉ admin cấp tài khoản). Tắt luôn "Confirm email" nếu muốn dùng ngay.
4. **Authentication → Users → Add user**: tạo tài khoản cho từng người (email + mật khẩu, tích Auto Confirm). Muốn đặt tên hiển thị, điền User Metadata: `{"display_name":"Tèo"}`.
5. Cấp quyền admin cho 1 tài khoản (sửa email):
   ```sql
   update profiles set is_admin = true where id = (select id from auth.users where email = 'admin@example.com');
   ```
6. **Project Settings → API**: copy `Project URL` và `anon public key` vào `config.js`.
7. Đưa lên GitHub, bật **Settings → Pages** (branch `main`, root). Mở link `https://<user>.github.io/<repo>/`.

## Cách chơi
- Mọi người đăng nhập → **Vào bàn**. Người vào đầu tiên là cái; cái bấm **Chia bài**.
- Hết ván, cái có thể **Chuyển cái** cho người khác. Số dư giữa từng cặp được cộng dồn qua các lượt (A cái vs B: B nợ 20k thì lượt sau vẫn nợ; khi B làm cái, sổ B–A được tính tiếp theo chiều ngược lại).
- Hệ số thưởng và tiền cược chỉnh trong bảng `config` (`stake`, `mult_xibang`, `mult_xidach`, `mult_ngulinh`).

## Voice chat
Nút **Vào voice** trên đầu trang. Dùng WebRTC (kết nối trực tiếp giữa các máy), tín hiệu đi qua Supabase Realtime.
- Điện thoại cần mở trang bằng **HTTPS** (GitHub Pages thỏa) và cho phép micro.
- Dùng STUN công cộng của Google. Một số mạng 4G/doanh nghiệp chặn kết nối trực tiếp, lúc đó cần thêm máy chủ TURN (khai báo trong `ICE` ở `index.html`).
- Phù hợp nhóm nhỏ (≤ 6 người).

## Bảo mật
Client chỉ được đọc dữ liệu. Mọi hành động đi qua hàm SQL `security definer`. Bộ bài nằm trong bảng `deck` không ai đọc được, bài trên tay chỉ chủ nhân thấy cho đến khi xét bài.
