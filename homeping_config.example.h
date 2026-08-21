// homeping_config.h - copy to variants/nrf52840/tracker-t1000-e/ next to variant.h (the Windows script writes this for you)
#pragma once
#define HOMEPING_NODE 0xa1b2c3d4u          // home node id: !a1b2c3d4 -> 0xa1b2c3d4u
#define HOMEPING_TEXT_SINGLE "ok"          // tap          (blank string = that press sends nothing)
#define HOMEPING_TEXT_DOUBLE "Come get me" // double tap   (+ stock position broadcast)
#define HOMEPING_TEXT_TRIPLE "I need some help!" // triple tap (replaces the stock GPS on/off toggle)
#define HOMEPING_GPS_TOGGLE 0              // 1 = keep the stock triple-tap GPS toggle instead of HOMEPING_TEXT_TRIPLE
#define HOMEPING_DOUBLE_SENDS_POSITION 1   // 0 = double tap is DM only
#define HOMEPING_ACK_BEEP 1                // 2 beeps when home ACKs, low boop on NAK
