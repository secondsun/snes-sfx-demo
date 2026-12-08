#pragma once
// Lightweight C++17 shim for CannonBall's stdint.hpp (avoids Boost dependency).
#define BOOST_STATIC_ASSERT_MSG(cond, msg) static_assert((cond), msg)
