/* Supabase settings shared by the landing pages and /admin.
   The publishable key is meant to be public: the database rules in
   supabase/setup.sql decide what it can read and write. */
window.LANDING_CONFIG = {
  SUPABASE_URL: 'https://lznkxdjvrslkwxwrdnwt.supabase.co',
  SUPABASE_KEY: 'sb_publishable_OM71dHJlqC8Y913-IUOzvA_CGHVndat',
  /* The landing page shown at the site root (/) */
  HOME_SLUG: 'zayed',
  /* Public address of the site, used inside the QR codes */
  SITE_URL: 'https://offers-gilt.vercel.app'
};
