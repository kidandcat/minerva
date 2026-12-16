idf_component_register(
    SRCS "app_main.c" "tft_ui.c"
    INCLUDE_DIRS "." "${CMAKE_CURRENT_BINARY_DIR}"
    REQUIRES bt nvs_flash driver esp_timer freertos
)

if(NOT CMAKE_BUILD_EARLY_EXPANSION)
    if(DEFINED ENV{KERNC} AND NOT "$ENV{KERNC}" STREQUAL "")
        set(KERNC_BIN "$ENV{KERNC}")
    else()
        find_program(KERNC_BIN NAMES kernc)
    endif()
    if(NOT KERNC_BIN)
        message(FATAL_ERROR "kernc compiler not found. Put kernc on PATH or set KERNC=/path/to/kernc.")
    endif()

    get_filename_component(CORE_KN "${CMAKE_CURRENT_LIST_DIR}/../../core/protocol.kn" ABSOLUTE)
    set(KN_GEN_C "${CMAKE_CURRENT_BINARY_DIR}/hfp_protocol_kn.c")

    add_custom_command(
        OUTPUT "${KN_GEN_C}"
        COMMAND "${KERNC_BIN}" build --emit-c "${CORE_KN}" -o "${KN_GEN_C}"
        DEPENDS "${CORE_KN}"
        COMMENT "Compiling Kernite HFP protocol (${CORE_KN} -> ${KN_GEN_C})"
        VERBATIM
    )
    add_custom_target(minerva_hfp_kernite_gen DEPENDS "${KN_GEN_C}")
    add_dependencies(${COMPONENT_LIB} minerva_hfp_kernite_gen)
    target_compile_options(${COMPONENT_LIB} PRIVATE -Wall -Wextra -Werror)
endif()
