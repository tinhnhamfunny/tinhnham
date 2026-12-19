# Tính Nhẩm Online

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
- Mọi người đăng nhập rồi tự bấm **Vào bàn** (không tự ngồi vào). Người vào đầu tiên là cái. Ván mới **tự mở**; nhà con bấm **Sẵn sàng**, đủ người thì hệ thống **tự chia bài**.
- Nhà con được Xì dách / Xì bàng thì bài tự mở, tự tính tiền. Giữa hai ván, cái bấm **✕** trên ô tên để mời nhà con rời bàn.
- Đang dùng Supabase: khi cập nhật bản mới, **chạy lại `supabase/schema.sql` trước** rồi mới đưa `index.html` lên.
- Hết ván, cái có thể **Chuyển cái** cho người khác. Số dư giữa từng cặp được cộng dồn qua các lượt (A cái vs B: B nợ 20k thì lượt sau vẫn nợ; khi B làm cái, sổ B–A được tính tiếp theo chiều ngược lại).
- Mỗi **tụ con tự chọn chip cược** 10k / 20k / 30k / 40k / 50k (mỗi mức một màu) trước khi chia bài; thắng/thua đúng mức đã chọn. Muốn thưởng thêm cho Xì dách/Xì bàng/Ngũ linh thì tăng `mult_*` trong bảng `config` (mặc định 1).

## Voice chat
Nút **Vào voice** trên đầu trang. Dùng WebRTC (kết nối trực tiếp giữa các máy), tín hiệu đi qua Supabase Realtime.
- Điện thoại cần mở trang bằng **HTTPS** (GitHub Pages thỏa) và cho phép micro.
- Dùng STUN công cộng của Google. Một số mạng 4G/doanh nghiệp chặn kết nối trực tiếp, lúc đó cần thêm máy chủ TURN (khai báo trong `ICE` ở `index.html`).
- Phù hợp nhóm nhỏ (≤ 6 người).

## Bảo mật
Client chỉ được đọc dữ liệu. Mọi hành động đi qua hàm SQL `security definer`. Bộ bài nằm trong bảng `deck` không ai đọc được, bài trên tay chỉ chủ nhân thấy cho đến khi xét bài.

## Chạy thử LOCAL (không cần Supabase)
```
node local/server.js
```
Mở http://localhost:3000. Khi `config.js` chưa điền Supabase, trang tự dùng máy chủ local (cùng luật chơi, sổ nợ, voice).
Tài khoản thử nghiệm tạo tự động trong `local/users.json`; dữ liệu lưu ở `local/data.json` (xoá file này để chơi lại từ đầu).
Mở nhiều tab, mỗi tab đăng nhập một tài khoản để thử nhiều người. Điện thoại trong cùng Wi-Fi: chạy `HOST=0.0.0.0 node local/server.js`
(lưu ý voice trên điện thoại cần HTTPS nên chỉ thử được voice giữa các tab trên máy tính).

## Phòng có ID + mật khẩu, tự đăng ký, tự khôi phục mật khẩu

- Người chơi **tự đăng ký** tài khoản trên màn đăng nhập (không cần cái tạo hộ). Sau đó nhập **ID phòng + mật khẩu phòng** mới vào được bàn.
- **Chế độ local:** ID/mật khẩu phòng nằm ở `local/room-access.txt` (tạo lần chạy đầu, không đẩy lên GitHub). Nhà cái/admin đổi trong game: nút 👤 → *Phòng chơi*. Đăng ký xong hệ thống cấp **mã khôi phục** (hiện một lần); quên mật khẩu → tab *Quên mật khẩu* → nhập tên đăng nhập + mã khôi phục + mật khẩu mới. Nút 👤 cho tạo mã mới.
- **Chế độ Supabase:** tên đăng nhập là email; đăng ký bằng `auth.signUp`, quên mật khẩu bằng email (`resetPasswordForEmail`). Chạy lại `supabase/schema.sql` để có bảng `room_access`, `room_members`; **đổi ngay mật khẩu phòng mặc định** (`update room_access set code='...', pass='...';`) hoặc trong game. Bật *Authentication → Email* trong Supabase và thêm URL trang vào *Redirect URLs*.
