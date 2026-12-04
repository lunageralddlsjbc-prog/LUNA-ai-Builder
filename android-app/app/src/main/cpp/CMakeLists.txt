cmake_minimum_required(VERSION 3.22.1)
project("luna_local_engine")

add_library(luna_local_engine SHARED luna_jni.cpp)

find_library(log-lib log)
target_link_libraries(luna_local_engine ${log-lib})
