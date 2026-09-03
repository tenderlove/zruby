/* regparse.c includes this unconditionally, but NO_SANITIZE's only use is
   inside the USE_ST_LIBRARY block we compile out. */
#define NO_SANITIZE(x, y) y
